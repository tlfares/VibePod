import SwiftUI
import UIKit
import Combine

struct LyricsView: View {
    let playerVM: PlayerViewModel
    @StateObject private var state: LyricsDisplayState
    @ObservedObject private var generator = LyricsGenerator.shared
    @ObservedObject private var wordSyncer = WordSyncGenerator.shared
    @State private var showLRCLIBLoading = false
    @State private var showLRCLIBError = false
    @State private var lrclibErrorMessage = ""
    /// LRCLIB answered but had nothing: the moment to offer generating them.
    @State private var lrclibFoundNothing = false
    @State private var aiAvailable = AIFeatures.isAvailable
    @AppStorage(Speechmatics.operatingPointKey) private var speechmaticsModel = Speechmatics.OperatingPoint.standard
    @ObservedObject private var translator = LyricsTranslator.shared
    @State private var sharing: LyricsShareRequest?
    @State private var marking: LyricsMarkRequest?
    @State private var breaking: LyricsLineBreakRequest?

    /// Over a full-screen video: always live, without the sing-along
    /// button.
    private let isOverlay: Bool
    /// How far past its column the view reaches (landscape), clipped by it.
    private let spread: CGFloat

    init(playerVM: PlayerViewModel, isOverlay: Bool = false, spread: CGFloat = 0) {
        self.playerVM = playerVM
        self.isOverlay = isOverlay
        self.spread = spread
        _state = StateObject(wrappedValue: LyricsDisplayState(playerVM: playerVM, alwaysVisible: isOverlay))
    }

    var body: some View {
        Group {
            if let lyrics = state.lyrics, lyrics.hasTimedLyrics {
                TimedLyricsUIKitView(
                    lyrics: lyrics,
                    credit: credit(for: lyrics),
                    loadID: state.loadID,
                    currentLineID: state.currentLineID,
                    wordTimings: state.wordTimings,
                    trailingLines: state.trailingLines,
                    translations: translator.translations,
                    isVisible: state.isVisible,
                    currentTime: { [playerService = playerVM.playerService] in playerService.preciseCurrentTime },
                    onSeek: playerVM.seek(to:),
                    // Holding a line: correct it, share it, and (paused, the
                    // lyrics standing still) mark the song's start or outro.
                    canCorrect: { [playerVM] in playerVM.currentSongHasLRC },
                    canMark: { [playerVM] in !playerVM.isPlaying && playerVM.currentSongHasLRC },
                    onCorrect: { [playerVM] line, text in playerVM.correctLyricLine(line, to: text) },
                    onReplaceAll: { [playerVM] replacement in playerVM.replaceInLyrics(replacement) },
                    onShare: { line in sharing = LyricsShareRequest(line: line) },
                    onMark: { [playerVM] line in
                        marking = playerVM.rawLine(for: line).map { LyricsMarkRequest(line: $0) }
                    },
                    onBreak: { [playerVM] line in
                        breaking = playerVM.rawLine(for: line).map { LyricsLineBreakRequest(line: $0) }
                    }
                )
            } else if let lyrics = state.lyrics, lyrics.hasPlainText {
                PlainLyricsUIKitView(text: lyrics.plainText)
            } else if showLRCLIBLoading || generationStage != nil {
                // The progress card stands alone. Faded out instead, the
                // glass buttons were drawn over the card while they went.
                Color.clear
            } else {
                noLyricsView
                    .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay {
            if showLRCLIBLoading {
                ZStack {
                    VStack(spacing: 14) {
                        TintedSpinner(color: .white.withAlphaComponent(0.7))
                        Text("Searching Lyrics...")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(28)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                }
            } else if let stage = generationStage {
                generationProgress(stage)
                    .transition(.blurReplace)
            }
        }
        .overlay(alignment: .top) {
            if let stage = wordSyncStage {
                loadingPill(stage.title)
                    .padding(.top, 12)
                    .transition(.blurReplace)
            } else if translator.isTranslating {
                loadingPill(String(localized: "Translating..."))
                    .padding(.top, 12)
                    .transition(.blurReplace)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if state.lyrics?.hasTimedLyrics == true, !isOverlay {
                // Spread, the column would cut it: it ends where the lines do.
                SingAlongButton()
                    .padding(.trailing, spread > 0 ? 12 : 0)
            }
        }
        .animation(.smooth, value: generationStage)
        .animation(.smooth, value: wordSyncStage)
        .animation(.smooth, value: translator.isTranslating)
        .alert("No Results", isPresented: $showLRCLIBError) {
            if lrclibFoundNothing && aiAvailable {
                Button("Generate with AI (Beta)") { generateLyrics() }
            }
            Button("Retry LRCLIB") { forceLRCLIB() }
            Button("Close", role: .cancel) {}
        } message: {
            Text(noResultsMessage)
        }
        // No accent colour anywhere in the full-screen player.
        .tint(.white)
        .sheet(item: $sharing) { request in
            LyricsShareSheet(playerVM: playerVM, startLine: request.line)
        }
        .sheet(item: $marking) { request in
            LyricsMarkSheet(playerVM: playerVM, line: request.line)
        }
        .sheet(item: $breaking) { request in
            LyricsLineBreakSheet(playerVM: playerVM, line: request.line)
        }
        .alert("Couldn't Generate Lyrics", isPresented: generationFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(generationFailure ?? "")
        }
        .alert("Couldn't Sync Word by Word", isPresented: wordSyncFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(wordSyncFailure ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: AIFeatures.didChangeNotification)) { _ in
            aiAvailable = AIFeatures.isAvailable
        }
        .translationTask(translator.configuration) { session in
            // Only to download the languages; used for this one batch.
            nonisolated(unsafe) let session = session
            await translator.translate(with: session)
        }
    }

    // MARK: AI lyrics

    private func credit(for lyrics: LRCLyrics) -> String? {
        if var credit = lyrics.aiCredit {
            // Syncs made before they were signed as such: the lyrics they
            // replaced are still remembered.
            if !credit.syncOnly, let song = playerVM.currentSong, let original = LyricsGenerator.original(for: song.id) {
                credit.syncOnly = true
                credit.source = LyricsGenerator.source(forStoredPath: original)
            }
            if !credit.syncOnly { return String(localized: "Transcribed and synced by \(credit.model) \u{2022} BETA") }
            if let source = credit.source { return String(localized: "Lyrics from \(source), synced by \(credit.model) \u{2022} BETA") }
            return String(localized: "Synced by \(credit.model) \u{2022} BETA")
        }
        if !state.wordTimings.isEmpty {
            if let source = playerVM.currentWordSyncSource { return String(localized: "Lyrics from \(source)") }
            return String(localized: "Words synced by AI \u{2022} BETA")
        }
        return nil
    }

    private var wordSyncStage: WordSyncGenerator.Stage? {
        playerVM.currentSong.flatMap { wordSyncer.stages[$0.id] }
    }

    private var wordSyncFailure: String? {
        playerVM.currentSong.flatMap { wordSyncer.failures[$0.id] }
    }

    private var wordSyncFailed: Binding<Bool> {
        Binding(
            get: { wordSyncFailure != nil },
            set: { shown in
                if !shown, let song = playerVM.currentSong { wordSyncer.clearFailure(for: song.id) }
            }
        )
    }

    /// Small, above the lyrics: they stay readable while the words sync
    /// or the translation comes.
    private func loadingPill(_ title: String) -> some View {
        HStack(spacing: 10) {
            TintedSpinner(color: .white.withAlphaComponent(0.7))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
    }

    private var generationStage: LyricsGenerator.Stage? {
        playerVM.currentSong.flatMap { generator.stages[$0.id] }
    }

    private var generationFailure: String? {
        playerVM.currentSong.flatMap { generator.failures[$0.id] }
    }

    private var generationFailed: Binding<Bool> {
        Binding(
            get: { generationFailure != nil },
            set: { shown in
                if !shown, let song = playerVM.currentSong { generator.clearFailure(for: song.id) }
            }
        )
    }

    private var noResultsMessage: String {
        guard lrclibFoundNothing else {
            return lrclibErrorMessage.isEmpty ? String(localized: "No lyrics found for this song.") : lrclibErrorMessage
        }
        if aiAvailable {
            return String(localized: "No lyrics found for this song. \(AIProvider.current.name) can transcribe its vocals and sync them for you. The song's audio is sent to \(AIProvider.current.name); you can delete the result anytime.")
        }
        return String(localized: "No lyrics found for this song. AI Features in Settings › Tools can generate them.")
    }

    private var generateLabel: some View {
        Label("Generate", systemImage: "sparkles")
            .font(.headline)
            .padding(.horizontal, 6)
    }

    /// Picking a model keeps it and generates with it, once the menu has
    /// closed: the loading card replaced the button while the menu was
    /// still shrinking back into it, over the card.
    private var speechmaticsModelPicker: some View {
        Section("Speechmatics Model") {
            ForEach(Speechmatics.OperatingPoint.allCases) { point in
                Button {
                    speechmaticsModel = point
                    Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        generateLyrics()
                    }
                } label: {
                    if point == speechmaticsModel {
                        Label(point.title, systemImage: "checkmark")
                    } else {
                        Text(point.title)
                    }
                }
            }
        }
    }

    private func generateLyrics() {
        guard let song = playerVM.currentSong else { return }
        generator.generate(for: song, in: playerVM.libraryService)
    }

    private func generationProgress(_ stage: LyricsGenerator.Stage) -> some View {
        VStack(spacing: 14) {
            TintedSpinner(color: .white.withAlphaComponent(0.7))
            VStack(spacing: 4) {
                Text(stage.title)
                    .font(.system(size: 15, weight: .medium))
                    .contentTransition(.opacity)
                Text("This can take a minute.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            BetaBadge()
        }
        .padding(28)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var noLyricsView: some View {
        VStack(spacing: 14) {
            Spacer()

            Image(systemName: "quote.bubble")
                .font(.system(size: 42, weight: .semibold))
                .foregroundStyle(.secondary)

            // Plain words: the sources and the LRC file's naming are
            // behind the button and in ··· › Match an LRC.
            Text("No lyrics for this song")
                .font(.system(size: 22, weight: .bold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 38)

            // With AI on, generating is offered from the start: no need to
            // wait for every source to come back empty first.
            HStack(spacing: 10) {
                Button {
                    searchLRCLIB()
                } label: {
                    Label(aiAvailable ? "Search" : "Search Lyrics", systemImage: "magnifyingglass")
                        .font(.headline)
                        .padding(.horizontal, 6)
                }
                if aiAvailable {
                    if Speechmatics.isOn {
                        // Held: Speechmatics' model, kept for the next ones.
                        Menu {
                            speechmaticsModelPicker
                        } label: {
                            generateLabel
                        } primaryAction: {
                            generateLyrics()
                        }
                        .menuStyle(.button)
                    } else {
                        Button {
                            generateLyrics()
                        } label: {
                            generateLabel
                        }
                    }
                }
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .padding(.top, 6)

            // Said before anything leaves the phone.
            if aiAvailable {
                Text("Generating sends the song’s audio to \(AIProvider.current.name) (beta).")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 38)
            }

            Spacer()
        }
    }

    private func searchLRCLIB() {
        guard let song = playerVM.currentSong else { return }
        showLRCLIBLoading = true
        let query = LyricsSearch.Query(title: song.title, artist: song.artist, album: song.album, duration: song.duration > 0 ? song.duration : nil)

        Task { @MainActor in
            let results = await LyricsSearch.search(query)
            showLRCLIBLoading = false
            guard !results.isEmpty else {
                lrclibFoundNothing = true
                lrclibErrorMessage = ""
                showLRCLIBError = true
                return
            }
            presentResults(results, for: song)
        }
    }

    /// LRCLIB alone, waited for as long as it takes.
    private func forceLRCLIB() {
        guard let song = playerVM.currentSong else { return }
        showLRCLIBLoading = true
        let query = LyricsSearch.Query(title: song.title, artist: song.artist, album: song.album, duration: song.duration > 0 ? song.duration : nil)
        Task { @MainActor in
            let found: [LyricsCandidate]
            do {
                found = try await LRCLIBSource.search(query, attempts: 4)
            } catch {
                showLRCLIBLoading = false
                lrclibFoundNothing = false
                lrclibErrorMessage = String(localized: "LRCLIB isn't responding: \(error.localizedDescription)")
                showLRCLIBError = true
                return
            }
            let results = LyricsSearch.rank(found, for: query)
            showLRCLIBLoading = false
            guard !results.isEmpty else {
                lrclibFoundNothing = true
                lrclibErrorMessage = ""
                showLRCLIBError = true
                return
            }
            presentResults(results, for: song)
        }
    }

    private func presentResults(_ results: [LyricsCandidate], for song: Song) {
            let vc = LRCLIBResultsViewController(
                results: results,
                song: song,
                tint: song.coverSheetTint,
                onSelect: { candidate in
                    playerVM.importCandidate(candidate, for: song)
                },
                onGenerate: {
                    LyricsGenerator.shared.generate(for: song, in: playerVM.libraryService)
                }
            )
            let nav = UINavigationController(rootViewController: vc)
            nav.navigationBar.prefersLargeTitles = true
            Self.topViewController()?.present(nav, animated: true)
    }

    private static func topViewController(
        base: UIViewController? = {
            // The key window: Now Playing has its own above the app's, and a
            // sheet presented from the app's opened behind the player.
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            return (scene?.keyWindow ?? scene?.windows.first)?.rootViewController
        }()
    ) -> UIViewController? {
        if let nav = base as? UINavigationController, let visible = nav.visibleViewController {
            return topViewController(base: visible)
        }
        if let presented = base?.presentedViewController {
            return topViewController(base: presented)
        }
        return base
    }
}

@MainActor
private final class LyricsDisplayState: ObservableObject {
    @Published private(set) var lyrics: LRCLyrics?
    @Published private(set) var currentLineID: LyricsLine.ID?
    @Published private(set) var wordTimings: [LyricsLine.ID: [WordTiming]]
    @Published private(set) var trailingLines: Set<LyricsLine.ID>
    @Published private(set) var isVisible: Bool
    @Published private(set) var loadID = 0

    private var cancellables = Set<AnyCancellable>()

    init(playerVM: PlayerViewModel, alwaysVisible: Bool = false) {
        lyrics = playerVM.currentLyrics
        currentLineID = playerVM.currentLyricLine?.id
        wordTimings = playerVM.currentWordTimings
        trailingLines = playerVM.currentTrailingLines
        isVisible = alwaysVisible || playerVM.showLyrics

        playerVM.$currentWordTimings
            .dropFirst()
            .sink { [weak self] timings in self?.wordTimings = timings }
            .store(in: &cancellables)

        playerVM.$currentTrailingLines
            .dropFirst()
            .sink { [weak self] lines in self?.trailingLines = lines }
            .store(in: &cancellables)

        playerVM.$currentLyrics
            .sink { [weak self] lyrics in
                guard let self else { return }
                self.lyrics = lyrics
                self.loadID &+= 1
            }
            .store(in: &cancellables)

        playerVM.lyricLine.$line
            .map { $0?.id }
            .removeDuplicates()
            .sink { [weak self] lineID in
                self?.currentLineID = lineID
            }
            .store(in: &cancellables)

        playerVM.$showLyrics
            .removeDuplicates()
            .sink { [weak self] isVisible in
                self?.isVisible = alwaysVisible || isVisible
            }
            .store(in: &cancellables)
    }
}

private struct TimedLyricsUIKitView: UIViewRepresentable {
    let lyrics: LRCLyrics
    /// Shown after the last line, like the songwriters in Apple Music.
    let credit: String?
    let loadID: Int
    let currentLineID: LyricsLine.ID?
    let wordTimings: [LyricsLine.ID: [WordTiming]]
    /// Lines a second singer sings, aligned to the trailing side.
    let trailingLines: Set<LyricsLine.ID>
    /// Original line → translation, shown small under it.
    let translations: [String: String]
    let isVisible: Bool
    /// The playback position, read every frame while words are lit.
    let currentTime: () -> TimeInterval
    let onSeek: (TimeInterval) -> Void
    let canCorrect: () -> Bool
    let canMark: () -> Bool
    let onCorrect: (LyricsLine, String) -> LyricsReplacement?
    let onReplaceAll: (LyricsReplacement) -> Void
    let onShare: (LyricsLine) -> Void
    let onMark: (LyricsLine) -> Void
    let onBreak: (LyricsLine) -> Void

    func makeUIView(context: Context) -> TimedLyricsTableView {
        // Built while the phone turns, its table's default dark background
        // faded out over the whole turn.
        var view: TimedLyricsTableView!
        UIView.performWithoutAnimation { view = TimedLyricsTableView() }
        return view
    }

    func updateUIView(_ view: TimedLyricsTableView, context: Context) {
        let offset = lyrics.offset
        view.configure(lines: lyrics.lines, loadID: loadID, currentLineID: currentLineID) { time in
            // Line timestamps include the [offset:] tag; playback time doesn't.
            onSeek(max(0, time - offset))
        }
        // Word times are on the lyrics' clock, like line timestamps.
        view.setWordTimings(wordTimings) { currentTime() + offset }
        view.setTrailingLines(trailingLines)
        view.setTranslations(translations)
        view.setCredit(credit)
        view.setLyricsVisible(isVisible)
        view.canCorrect = canCorrect
        view.canMark = canMark
        view.onCorrect = onCorrect
        view.onReplaceAll = onReplaceAll
        view.onShare = onShare
        view.onMark = onMark
        view.onBreak = onBreak
    }

}

/// A display link for drawings that follow the playback position: it rests
/// once playback is paused and the drawing has stopped changing, and wakes
/// as soon as playback resumes or the position moves (a seek).
@MainActor
final class PlaybackDisplayLink {
    private var link: CADisplayLink?
    private var wake: AnyCancellable?
    private var lastTime: TimeInterval?
    private var stillTicks = 0
    private let onTick: @MainActor () -> Void

    init(onTick: @escaping @MainActor () -> Void) {
        self.onTick = onTick
    }

    var isRunning: Bool { link != nil }

    func start() {
        stop()
        let link = CADisplayLink(target: Target(self), selector: #selector(Target.tick))
        link.preferredFrameRateRange = ThermalFrameRate.range
        ThermalFrameRate.follow(link)
        link.add(to: .main, forMode: .common)
        self.link = link
        let player = MusicPlayerService.shared
        // Published on the main actor, where the player lives.
        nonisolated(unsafe) weak var owner = self
        wake = Publishers.Merge(
            player.$isPlaying.removeDuplicates().map { _ in () },
            player.$currentTime.removeDuplicates().map { _ in () }
        ).sink {
            MainActor.assumeIsolated { owner?.wakeUp() }
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        wake = nil
        stillTicks = 0
        lastTime = nil
    }

    func wakeUp() {
        stillTicks = 0
        link?.isPaused = false
    }

    /// Each tick, the time drawn and whether the drawing has come to rest.
    func note(time: TimeInterval, settled: Bool = true) {
        defer { lastTime = time }
        guard settled, time == lastTime, !MusicPlayerService.shared.isPlaying else {
            stillTicks = 0
            return
        }
        stillTicks += 1
        if stillTicks >= 6 { link?.isPaused = true }
    }

    /// The display link holds its target strongly.
    @MainActor private final class Target {
        weak var owner: PlaybackDisplayLink?
        init(_ owner: PlaybackDisplayLink) { self.owner = owner }
        @objc func tick() { owner?.onTick() }
    }
}

/// A layout pass each frame while running: carries a transition of the
/// view's own to its end once nothing else lays the view out.
@MainActor
private final class FrameClock {
    private var link: CADisplayLink?
    private let onTick: @MainActor () -> Void

    init(onTick: @escaping @MainActor () -> Void) {
        self.onTick = onTick
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: Target(self), selector: #selector(Target.tick(_:)))
        link.preferredFrameRateRange = ThermalFrameRate.range
        ThermalFrameRate.follow(link)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    /// The display link holds its target strongly; it ends with its owner.
    @MainActor private final class Target {
        weak var owner: FrameClock?
        init(_ owner: FrameClock) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { return link.invalidate() }
            owner.onTick()
        }
    }
}

private final class TimedLyricsTableView: UIView, UITableViewDataSource, UITableViewDelegate {
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let edgeFadeMask = CAGradientLayer()
    private let feedback = UIImpactFeedbackGenerator(style: .light)
    private var lines: [LyricsLine] = []
    private var currentLineID: LyricsLine.ID?
    private var currentLineIndex: Int?
    private var linesToken: (loadID: Int, count: Int, first: UUID?, last: UUID?) = (0, 0, nil, nil)
    private var onSeek: ((TimeInterval) -> Void)?
    var canCorrect: (() -> Bool)?
    var canMark: (() -> Bool)?
    var onCorrect: ((LyricsLine, String) -> LyricsReplacement?)?
    var onReplaceAll: ((LyricsReplacement) -> Void)?
    var onShare: ((LyricsLine) -> Void)?
    var onMark: ((LyricsLine) -> Void)?
    var onBreak: ((LyricsLine) -> Void)?
    private var autoScrollEnabled = true
    private var isLyricsVisible = false
    private var lastViewportHeight: CGFloat = 0
    private var measuredWidth: CGFloat = 0
    private var rowHeightCache: [LyricsLine.ID: CGFloat] = [:]
    private var pendingOpeningScroll = false
    private var lastPlaybackScrollAt: TimeInterval = 0
    private var openingScrollAnimator: UIViewPropertyAnimator?
    private var resumeAutoScrollWork: DispatchWorkItem?
    private var wordTimings: [LyricsLine.ID: [WordTiming]] = [:]
    private var trailingLines: Set<LyricsLine.ID> = []
    private var translations: [String: String] = [:]
    private var lyricsTime: (() -> TimeInterval)?
    private lazy var wordClock = PlaybackDisplayLink { [weak self] in self?.updateCurrentWords() }
    private var playerVisibility: AnyCancellable?
    /// Lyrics on screen right now, and when the last ones left: turning
    /// the phone rebuilds them, and the new ones carry on from the current
    /// line instead of rising from the top again.
    private static var shownCount = 0
    private static var lastShownAt: CFTimeInterval = 0
    /// The room above the first line on its way to a new size, and the
    /// video it was last laid out for.
    private var topRoom: (from: CGFloat, start: CFTimeInterval)?
    private var roomFollowsVideo: Bool?
    private lazy var roomClock = FrameClock { [weak self] in self?.setNeedsLayout() }
    /// The video header's own spring.
    private static let roomSpring = Spring(duration: 0.6, bounce: 0.12)

    override init(frame: CGRect) {
        super.init(frame: frame)

        backgroundColor = .clear
        clipsToBounds = true
        // Closed in lyrics mode, the player's words kept being drawn every
        // frame in its hidden window.
        playerVisibility = NowPlayingVisibility.watch { [weak self] in self?.updateWordClock() }

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.backgroundColor = .clear
        tableView.isOpaque = false
        tableView.separatorStyle = .none
        tableView.showsVerticalScrollIndicator = false
        tableView.contentInsetAdjustmentBehavior = .never
        // The lines keep their own margins: in landscape, reaching under
        // the Dynamic Island's side, they'd otherwise start further in than
        // the slider below them (and be measured for the wrong width).
        tableView.insetsContentViewsToSafeArea = false
        // The lyrics fade out on their own: no bar's edge over them (in the
        // Mac's full screen it showed as a gray band).
        if MacApp.isActive {
            tableView.topEdgeEffect.isHidden = true
            tableView.bottomEdgeEffect.isHidden = true
        }
        tableView.estimatedRowHeight = 0
        // Its fades (opening from the line under the title, closing into
        // it) draw each row faded in place: rows don't overlap, and the
        // whole table needn't be drawn once more off screen every frame.
        tableView.layer.allowsGroupOpacity = false
        tableView.keyboardDismissMode = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(TimedLyricsCell.self, forCellReuseIdentifier: TimedLyricsCell.reuseID)
        edgeFadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        edgeFadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        edgeFadeMask.colors = [
            UIColor.clear.cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor
        ]
        layer.mask = edgeFadeMask
        addSubview(tableView)

        NSLayoutConstraint.activate([
            tableView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tableView.topAnchor.constraint(equalTo: topAnchor),
            tableView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        feedback.prepare()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        // The first layout lands at once: during the phone's turn the table
        // grew out of the corner, a dark square under the cover.
        guard tableView.bounds.isEmpty else { return layoutContent() }
        UIView.performWithoutAnimation {
            layoutContent()
            tableView.layoutIfNeeded()
        }
    }

    private func layoutContent() {
        super.layoutSubviews()
        let viewportHeight = bounds.height
        guard viewportHeight > 0 else { return }
        updateLyricsEdgeFade(edgeFadeMask, bounds: tableView.bounds)
        if abs(measuredWidth - bounds.width) > 0.5 {
            measuredWidth = bounds.width
            rowHeightCache.removeAll(keepingCapacity: true)
            tableView.reloadData()
            // Rows change height with the width: once the turn is over, an
            // offset from the other orientation can point past the last
            // line, an empty screen.
            DispatchQueue.main.async { [weak self] in self?.settleAfterResize() }
        }
        // The music video above (upright): the first lines start near the
        // top, not half way down, until the song reaches them. Without it,
        // the first line starts mid-screen as usual.
        let videoAbove = MusicVideoPlayer.shared.shownSongID != nil && traitCollection.verticalSizeClass == .regular
        guard abs(lastViewportHeight - viewportHeight) > 0.5 || topRoom != nil || videoAbove != roomFollowsVideo else { return }
        lastViewportHeight = viewportHeight
        let centeringInset = max(140, viewportHeight * 0.46)
        var topInset = videoAbove ? max(20, viewportHeight * 0.08) : centeringInset
        // The video coming or going moves an early line between the middle
        // and the top: it travels there with the header's spring, where it
        // jumped a third of the screen in one frame.
        if let follows = roomFollowsVideo, follows != videoAbove, isLyricsVisible, window != nil,
           !UIAccessibility.isReduceMotionEnabled {
            topRoom = (from: tableView.contentInset.top, start: CACurrentMediaTime())
            roomClock.start()
        }
        roomFollowsVideo = videoAbove
        if let room = topRoom {
            let elapsed = CACurrentMediaTime() - room.start
            if elapsed < Self.roomSpring.settlingDuration {
                topInset = room.from + (topInset - room.from) * Self.roomSpring.value(target: 1.0, time: elapsed)
            } else {
                topRoom = nil
                roomClock.stop()
            }
        }
        tableView.contentInset = UIEdgeInsets(top: topInset, left: 0, bottom: centeringInset, right: 0)
        tableView.verticalScrollIndicatorInsets = tableView.contentInset
        if isLyricsVisible && autoScrollEnabled && !pendingOpeningScroll {
            scrollToCurrentLine(animated: false)
        }
    }

    private func settleAfterResize() {
        guard tableView.bounds.height > 0, !tableView.isDragging, !tableView.isDecelerating else { return }
        if isLyricsVisible && autoScrollEnabled && !pendingOpeningScroll {
            scrollToCurrentLine(animated: false)
            return
        }
        let minimumY = -tableView.adjustedContentInset.top
        let maximumY = max(minimumY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let y = min(max(tableView.contentOffset.y, minimumY), maximumY)
        if y != tableView.contentOffset.y { tableView.setContentOffset(CGPoint(x: 0, y: y), animated: false) }
    }

    func setCredit(_ credit: String?) {
        guard (tableView.tableFooterView as? UILabel)?.text != credit else { return }
        guard let credit else {
            tableView.tableFooterView = nil
            return
        }
        let label = CreditLabel()
        label.text = credit
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = UIColor.white.withAlphaComponent(0.42)
        label.numberOfLines = 0
        label.frame.size.height = 64
        tableView.tableFooterView = label
    }

    /// Indented like the lyrics, below the last line.
    private final class CreditLabel: UILabel {
        override func drawText(in rect: CGRect) {
            super.drawText(in: rect.inset(by: UIEdgeInsets(top: 18, left: 28, bottom: 0, right: 28)))
        }
    }

    func setWordTimings(_ timings: [LyricsLine.ID: [WordTiming]], lyricsTime: @escaping () -> TimeInterval) {
        self.lyricsTime = lyricsTime
        guard timings != wordTimings else { return }
        wordTimings = timings
        updateVisibleCells(animated: false)
        updateWordClock()
    }

    func setTrailingLines(_ lines: Set<LyricsLine.ID>) {
        guard lines != trailingLines else { return }
        trailingLines = lines
        updateVisibleCells(animated: false)
    }

    /// Rows grow to make room, in place, and the current line stays put.
    func setTranslations(_ translations: [String: String]) {
        guard translations != self.translations else { return }
        self.translations = translations
        rowHeightCache.removeAll(keepingCapacity: true)
        updateVisibleCells(animated: false)
        guard window != nil, !lines.isEmpty else { return tableView.reloadData() }
        UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.tableView.performBatchUpdates(nil)
            if self.isLyricsVisible && self.autoScrollEnabled && !self.pendingOpeningScroll {
                self.scrollToCurrentLine(animated: false)
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateWordClock()
        // Off screen, no layout comes to end the room's spring: its clock
        // would tick on for nothing.
        if window == nil, topRoom != nil {
            topRoom = nil
            roomClock.stop()
        }
    }

    /// Every frame while synced words show, so they fill as smoothly as
    /// they're sung.
    private func updateWordClock() {
        let shouldRun = isOnScreen && isLyricsVisible && !wordTimings.isEmpty
        guard shouldRun != wordClock.isRunning else { return }
        wordClock.stop()
        guard shouldRun else { return }
        wordClock.start()
        updateCurrentWords()
    }

    private func updateCurrentWords() {
        guard let time = lyricsTime?() else { return }
        // The copy landing in the line's place is lit along with it.
        flyingReplica?.updateWords(at: time)
        guard let row = currentLineIndex,
              let cell = tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? TimedLyricsCell else { return }
        cell.updateWords(at: time)
        wordClock.note(time: time)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        guard isLyricsVisible, (window == nil) != (newWindow == nil) else { return }
        noteShown(newWindow != nil)
    }

    private func noteShown(_ shown: Bool) {
        Self.shownCount = max(0, Self.shownCount + (shown ? 1 : -1))
        if !shown { Self.lastShownAt = CACurrentMediaTime() }
    }

    func setLyricsVisible(_ isVisible: Bool) {
        guard isLyricsVisible != isVisible else { return }
        // Others still on screen, or just gone: the same lyrics rebuilt.
        let continues = Self.shownCount > 0 || CACurrentMediaTime() - Self.lastShownAt < 0.6
        isLyricsVisible = isVisible
        if window != nil { noteShown(isVisible) }
        defer { updateWordClock() }

        if isVisible {
            LyricPreviewFlight.shared.lyricsShown(self)
            resetFold()
            autoScrollEnabled = true
            lastPlaybackScrollAt = 0
            updateVisibleCells(animated: false)
            if LyricPreviewFlight.shared.isWaiting {
                // The line under the title flies in: the lyrics show at
                // their current line at once, where it lands.
                pendingOpeningScroll = true
                awaitFlight(attempt: 0)
            } else if continues {
                pendingOpeningScroll = false
                DispatchQueue.main.async { [weak self] in self?.scrollToCurrentLine(animated: false) }
            } else {
                beginOpeningScroll()
            }
        } else {
            pendingOpeningScroll = false
            if let openingScrollAnimator {
                openingScrollAnimator.stopAnimation(false)
                openingScrollAnimator.finishAnimation(at: .current)
                self.openingScrollAnimator = nil
            }
        }
    }

    func configure(
        lines: [LyricsLine],
        loadID: Int,
        currentLineID: LyricsLine.ID?,
        onSeek: @escaping (TimeInterval) -> Void
    ) {
        self.onSeek = onSeek

        let token = (loadID, lines.count, lines.first?.id, lines.last?.id)
        let linesChanged = token != linesToken
        if linesChanged {
            self.lines = lines
            linesToken = token
            autoScrollEnabled = true
            pendingOpeningScroll = true
            rowHeightCache.removeAll(keepingCapacity: true)
            tableView.reloadData()
        }

        let currentLineChanged = self.currentLineID != currentLineID
        // Just opened, the line sung known only now: there at once too.
        let findsLine = self.currentLineID == nil && CACurrentMediaTime() - openedAt < 0.8
        self.currentLineID = currentLineID
        currentLineIndex = currentLineID.flatMap { id in lines.firstIndex(where: { $0.id == id }) }
        guard linesChanged || currentLineChanged else { return }

        if linesChanged {
            if isLyricsVisible {
                beginOpeningScroll()
            }
            return
        }

        // The preview's copy is still landing on the line just left: on to
        // the next one, it settles as its line does.
        if let flyingRow, currentLineIndex != flyingRow {
            let followsOn = currentLineIndex == flyingRow + 1
            if followsOn { flyingReplica?.moveOn() }
            LyricPreviewFlight.shared.handOver(followsOn: followsOn)
        }

        // Always update visual highlights/opacities when the current line changes and lyrics are visible,
        // even if the user has scrolled manually (autoScrollEnabled == false).
        if isLyricsVisible {
            updateVisibleCells(animated: true)
            updateCurrentWords()
        }

        // Auto-scrolling is only performed if auto-scroll is enabled and we are not in opening scroll
        guard isLyricsVisible, autoScrollEnabled, !pendingOpeningScroll else {
            return
        }

        let now = CACurrentMediaTime()
        if now - lastPlaybackScrollAt < 0.3 || (findsLine && (currentLineIndex ?? 0) > 1) {
            scrollToCurrentLine(animated: false)
            return
        }
        lastPlaybackScrollAt = now
        DispatchQueue.main.async { [weak self] in
            self?.scrollToCurrentLine(
                animated: true,
                duration: 0.45,
                curve: .curveEaseOut,
                usesGentleDeceleration: true
            )
        }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        lines.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: TimedLyricsCell.reuseID, for: indexPath) as! TimedLyricsCell
        configure(cell, at: indexPath, animated: false)
        return cell
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        guard lines.indices.contains(indexPath.row) else { return 56 }
        let line = lines[indexPath.row]
        if let cached = rowHeightCache[line.id] { return cached }
        let availableWidth = max(1, tableView.bounds.width - 56)
        let text = TimedLyricsCell.displayText(for: line)
        var height = TimedLyricsCell.textHeight(text, font: TimedLyricsCell.lyricFont, width: availableWidth) + 18
        if !line.isInstrumentalGap, let translation = translations[line.text] {
            height += TimedLyricsCell.translationSpacing + TimedLyricsCell.textHeight(translation, font: TimedLyricsCell.translationFont, width: availableWidth)
        }
        rowHeightCache[line.id] = height
        return height
    }

    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard lines.indices.contains(indexPath.row) else { return nil }
        let line = lines[indexPath.row]
        guard !line.isInstrumentalGap else { return nil }
        let corrects = canCorrect?() == true
        let marks = canMark?() == true
        // The hold stops the follow: the menu's line stays where it is.
        autoScrollEnabled = false
        resumeAutoScrollWork?.cancel()
        return fixedContextMenu(identifier: nil, previewProvider: nil) { [weak self] _ in
            var children: [UIMenuElement] = [
                UIAction(title: String(localized: "Share Lyrics…"), image: UIImage(systemName: "square.and.arrow.up")) { _ in self?.onShare?(line) }
            ]
            if corrects {
                children.append(UIAction(title: String(localized: "Correct Line…"), image: UIImage(systemName: "pencil")) { _ in self?.askCorrection(for: line) })
            }
            if marks {
                children.append(UIAction(title: String(localized: "Line Breaks…"), image: UIImage(systemName: "arrow.turn.down.left")) { _ in self?.onBreak?(line) })
                children.append(UIAction(title: String(localized: "Song Start & Outro…"), image: UIImage(systemName: "text.line.first.and.arrowtriangle.forward")) { _ in self?.onMark?(line) })
            }
            return UIMenu(children: children)
        }
    }

    func tableView(_ tableView: UITableView, previewForHighlightingContextMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        nil
    }

    func tableView(_ tableView: UITableView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        scheduleAutoScrollResume()
    }

    private func askCorrection(for line: LyricsLine) {
        guard var top = window?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let alert = UIAlertController(title: String(localized: "Correct Line"), message: nil, preferredStyle: .alert)
        alert.addTextField { field in
            field.text = line.text
            field.autocapitalizationType = .sentences
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, text != line.text else { return }
            guard let replacement = self?.onCorrect?(line, text) else { return }
            self?.offerReplaceAll(replacement)
        })
        top.present(alert, animated: true)
    }

    /// The same words in other lines: replaced in all of them, if wanted.
    private func offerReplaceAll(_ replacement: LyricsReplacement) {
        guard var top = window?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let message = replacement.count == 1
            ? String(localized: "“\(replacement.old)” is in one other line. Replace it with “\(replacement.new)” there too?")
            : String(localized: "“\(replacement.old)” is in \(replacement.count) other lines. Replace it with “\(replacement.new)” in all of them?")
        let alert = UIAlertController(title: String(localized: "Replace Everywhere?"), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Only This Line"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Replace All"), style: .default) { [weak self] _ in
            self?.onReplaceAll?(replacement)
        })
        top.present(alert, animated: true)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard lines.indices.contains(indexPath.row) else { return }
        let line = lines[indexPath.row]
        autoScrollEnabled = true
        currentLineID = line.id
        currentLineIndex = indexPath.row
        feedback.impactOccurred(intensity: 0.55)
        feedback.prepare()
        updateVisibleCells(animated: true)
        scrollToCurrentLine(animated: true, duration: 0.24, curve: .curveEaseOut)
        onSeek?(line.time)
        updateCurrentWords()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        autoScrollEnabled = false
        resumeAutoScrollWork?.cancel()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleAutoScrollResume() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleAutoScrollResume()
    }

    /// Like Music: after browsing the lyrics, follow the song again.
    private func scheduleAutoScrollResume() {
        resumeAutoScrollWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.tableView.isDragging, !self.tableView.isDecelerating else { return }
            self.autoScrollEnabled = true
            self.scrollToCurrentLine(animated: true, duration: 0.6, curve: .curveEaseOut, usesGentleDeceleration: true)
        }
        resumeAutoScrollWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// The row the preview line's copy flies to: hidden until it lands.
    private var flyingRow: Int?
    /// The copy of that row landing in its place.
    private weak var flyingReplica: TimedLyricsCell?

    /// Once these lyrics are laid out and showing (upright, they slide in
    /// a moment later): the copy of the line under the title lands on
    /// the current line.
    private func awaitFlight(attempt: Int) {
        guard isLyricsVisible else { return }
        let flights = LyricPreviewFlight.shared
        guard flights.isWaiting else { return beginOpeningScroll() }
        guard let window, tableView.bounds.height > 0, alphaOnScreen > 0.01 else {
            guard attempt < 45 else {
                flights.cancel(animated: true)
                return beginOpeningScroll()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
                self?.awaitFlight(attempt: attempt + 1)
            }
            return
        }
        // Only onto a sung line on the usual side.
        // No line sung yet: the copy has nowhere to land, it fades now.
        guard let row = currentLineIndex.flatMap({ lines.indices.contains($0) ? $0 : nil }) else {
            flights.cancel(animated: true)
            return beginOpeningScroll()
        }
        let line = lines[row]
        let text = line.isInstrumentalGap || trailingLines.contains(line.id) ? nil : line.text
        guard let flight = flights.take(text: text, in: window) else { return beginOpeningScroll() }

        pendingOpeningScroll = false
        resetFold()
        scrollToCurrentLine(animated: false)
        tableView.layoutIfNeeded()
        guard let cell = tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? TimedLyricsCell else {
            flights.cancel(animated: true)
            return
        }
        cell.layoutIfNeeded()
        let target = cell.contentView.convert(cell.lineFrame, to: window)
        guard let replica = cell.replica() else {
            flights.cancel(animated: true)
            return beginOpeningScroll()
        }
        if let time = lyricsTime?() { replica.cell.updateWords(at: time) }
        flyingRow = row
        flyingReplica = replica.cell
        cell.contentView.alpha = 0
        flights.land(flight, on: target, font: TimedLyricsCell.lyricFont, replica: replica.view, lines: cell.textLines(), unfold: { [weak self] origin, scale in
            self?.unfold(row: row, from: origin, scale: scale) ?? {}
        }, follow: { [weak self] in
            // The line as seen (the table unfolding, a scroll included).
            guard let self, let window = self.window,
                  let cell = self.tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? TimedLyricsCell,
                  !cell.contentView.layer.hasPendingAnimation,
                  let layer = cell.contentView.layer.presentation(), let base = window.layer.presentation() else { return nil }
            return layer.convert(cell.lineFrame, to: base)
        }) { [weak self] in
            guard let self, self.flyingRow == row else { return }
            self.flyingRow = nil
            self.flyingReplica = nil
            // The copy looks just like it: one swaps for the other.
            self.tableView.cellForRow(at: IndexPath(row: row, section: 0))?.contentView.alpha = 1
        }
    }

    /// The row flying back under the title as the lyrics close: hidden.
    private var returningRow: Int?

    /// Opening from the line under the title: the whole table starts drawn
    /// small, its current line on that one (`origin`, in the window, as
    /// seen), and grows into place around it, fading in. Returns what
    /// brings it there, run by the flight's spring.
    private func unfold(row: Int, from origin: CGPoint, scale: CGFloat) -> () -> Void {
        guard let window, let cell = tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? TimedLyricsCell else { return {} }
        resetFold()
        let line = cell.contentView.convert(cell.lineFrame.origin, to: self)
        // Where this view shows now: it may still be sliding in.
        let seen = (layer.presentation() ?? layer).convert(CGPoint.zero, to: window.layer.presentation() ?? window.layer)
        tableView.transform = Self.placing(line, at: CGPoint(x: origin.x - seen.x, y: origin.y - seen.y), scale: scale, center: tableView.center)
        tableView.alpha = 0
        UIView.animate(withDuration: 0.42, delay: 0.05, options: [.curveEaseOut, .allowUserInteraction]) {
            self.tableView.alpha = 1
        }
        return { [weak self] in self?.tableView.transform = .identity }
    }

    /// The current line as the lyrics close, to fly back under the title:
    /// where it shows (in the window) and how it's set. Its row hides.
    func lineForReturn() -> (text: String, frame: CGRect, replica: UIView, lines: [LyricTextLine])? {
        guard isLyricsVisible, flyingRow == nil, let window,
              let row = currentLineIndex, lines.indices.contains(row),
              !lines[row].isInstrumentalGap, !trailingLines.contains(lines[row].id),
              let cell = tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? TimedLyricsCell else { return nil }
        let frame = cell.contentView.convert(cell.lineFrame, to: window)
        // Scrolled away (or under the faded edges): nothing to fly.
        let shown = convert(bounds, to: window).insetBy(dx: 0, dy: bounds.height * 0.12)
        guard shown.contains(CGPoint(x: frame.minX, y: frame.minY + TimedLyricsCell.lyricFont.lineHeight / 2)),
              let replica = cell.replica() else { return nil }
        if let time = lyricsTime?() { replica.cell.updateWords(at: time) }
        returningRow = row
        let textLines = cell.textLines()
        cell.contentView.alpha = 0
        return (lines[row].text, frame, replica.view, textLines)
    }

    /// The lyrics fold back into the line under the title with their
    /// current line (`origin`, in the window, where they end), fading out.
    /// Returns what takes them there, run by the flight's spring.
    func fold(to origin: CGPoint, scale: CGFloat) -> () -> Void {
        guard let row = returningRow, let window,
              let cell = tableView.cellForRow(at: IndexPath(row: row, section: 0)) as? TimedLyricsCell else { return {} }
        let line = cell.contentView.convert(cell.lineFrame.origin, to: self)
        let wanted = convert(origin, from: window)
        let folded = Self.placing(line, at: wanted, scale: scale, center: tableView.center)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
            self.tableView.alpha = 0
        }
        return { [weak self] in self?.tableView.transform = folded }
    }

    /// Back as it was, unfolded and every row showing.
    private func resetFold() {
        tableView.layer.removeAnimation(forKey: "transform")
        tableView.layer.removeAnimation(forKey: "opacity")
        if tableView.transform != .identity { tableView.transform = .identity }
        if tableView.alpha != 1 { tableView.alpha = 1 }
        if let row = returningRow {
            returningRow = nil
            tableView.cellForRow(at: IndexPath(row: row, section: 0))?.contentView.alpha = row == flyingRow ? 0 : 1
        }
    }

    /// The table's transform that puts the point `line` (in this view)
    /// at `point`, drawn `scale` times as large.
    private static func placing(_ line: CGPoint, at point: CGPoint, scale: CGFloat, center: CGPoint) -> CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                          tx: point.x - center.x - scale * (line.x - center.x),
                          ty: point.y - center.y - scale * (line.y - center.y))
    }

    /// The lyrics open at the line being sung, at once: scrolled down from
    /// the very top each time, a song well under way ran through all its lines.
    private func beginOpeningScroll() {
        pendingOpeningScroll = true
        openedAt = CACurrentMediaTime()
        scrollToCurrentLine(animated: false)
        // Again once laid out: the rows' heights are only guessed before.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isLyricsVisible else { return }
            self.pendingOpeningScroll = false
            guard self.autoScrollEnabled else { return }
            self.scrollToCurrentLine(animated: false)
        }
    }

    private var openedAt: CFTimeInterval = 0

    private func updateVisibleCells(animated: Bool) {
        for indexPath in tableView.indexPathsForVisibleRows ?? [] {
            guard let cell = tableView.cellForRow(at: indexPath) as? TimedLyricsCell else { continue }
            configure(cell, at: indexPath, animated: animated)
        }
    }

    private func configure(_ cell: TimedLyricsCell, at indexPath: IndexPath, animated: Bool) {
        // A cell (re)drawn while the clock rests is brought to the sung point.
        wordClock.wakeUp()
        guard lines.indices.contains(indexPath.row) else { return }
        // The line the preview's copy is landing on shows once it has.
        let shownAlpha: CGFloat = indexPath.row == flyingRow || indexPath.row == returningRow ? 0 : 1
        if cell.contentView.alpha != shownAlpha { cell.contentView.alpha = shownAlpha }
        cell.configure(
            line: lines[indexPath.row],
            wordTimings: wordTimings[lines[indexPath.row].id],
            isTrailing: trailingLines.contains(lines[indexPath.row].id),
            translation: translations[lines[indexPath.row].text],
            isCurrent: lines[indexPath.row].id == currentLineID,
            isPast: currentLineIndex.map { indexPath.row < $0 } ?? false,
            animated: animated
        )
    }

    private func scrollToCurrentLine(
        animated: Bool,
        duration: TimeInterval = 0.48,
        curve: UIView.AnimationOptions = .curveEaseInOut,
        usesGentleDeceleration: Bool = false
    ) {
        guard tableView.bounds.height > 0, !lines.isEmpty else { return }

        tableView.layoutIfNeeded()
        let minimumY = -tableView.adjustedContentInset.top
        // Before the first line (the song restarted): back to the top.
        let row = currentLineID.flatMap { id in lines.firstIndex { $0.id == id } }
        let proposedY = row.map { tableView.rectForRow(at: IndexPath(row: $0, section: 0)).midY - tableView.bounds.height * 0.5 } ?? minimumY
        let maximumY = max(minimumY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let target = CGPoint(x: 0, y: min(max(proposedY, minimumY), maximumY))

        guard animated else {
            openingScrollAnimator?.stopAnimation(true)
            openingScrollAnimator = nil
            tableView.setContentOffset(target, animated: false)
            return
        }

        if let openingScrollAnimator {
            openingScrollAnimator.stopAnimation(false)
            openingScrollAnimator.finishAnimation(at: .current)
            self.openingScrollAnimator = nil
        }

        if usesGentleDeceleration {
            let timing = UISpringTimingParameters(dampingRatio: 1, initialVelocity: .zero)
            let animator = UIViewPropertyAnimator(duration: duration + 0.15, timingParameters: timing)
            animator.addAnimations {
                self.tableView.setContentOffset(target, animated: false)
            }
            animator.addCompletion { [weak self, weak animator] _ in
                guard self?.openingScrollAnimator === animator else { return }
                self?.openingScrollAnimator = nil
            }
            openingScrollAnimator = animator
            animator.startAnimation()
            return
        }

        UIView.animate(
            withDuration: duration,
            delay: 0,
            options: [.allowUserInteraction, .beginFromCurrentState, curve],
            animations: {
                self.tableView.setContentOffset(target, animated: false)
            }
        )
    }
}

private final class TimedLyricsCell: UITableViewCell {
    static let reuseID = "TimedLyricsCell"
    static let lyricFont = UIFont.systemFont(ofSize: 30, weight: .bold)
    static let gapText = "• • •"
    static let translationFont = UIFont.systemFont(ofSize: 18, weight: .semibold)
    static let translationSpacing: CGFloat = 4
    /// How dim sung lines are.
    static let pastAlpha: CGFloat = 0.3
    private let lyricLabel = UILabel()
    /// The line in the language picked in Settings, small under it.
    private let translationLabel = UILabel()
    /// Shown instead of the label for lines synced word by word.
    private let wordView = WordSyncedLineView()
    private var line: LyricsLine?
    private var wordTimings: [WordTiming]?
    private var isTrailing = false
    private var isCurrent = false
    private var isPast = false

    /// What carries the line's highlight: the label, or the synced words.
    private var lineView: UIView {
        wordTimings == nil ? lyricLabel : wordView
    }

    /// Where the line's text is drawn, in the content view.
    var lineFrame: CGRect { lyricLabel.frame }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none

        lyricLabel.font = Self.lyricFont
        lyricLabel.textColor = .white
        lyricLabel.numberOfLines = 0
        lyricLabel.textAlignment = .natural
        contentView.addSubview(lyricLabel)
        wordView.isHidden = true
        contentView.addSubview(wordView)
        translationLabel.font = Self.translationFont
        translationLabel.textColor = .white
        translationLabel.numberOfLines = 0
        translationLabel.isHidden = true
        contentView.addSubview(translationLabel)
    }

    static func textHeight(_ text: String, font: UIFont, width: CGFloat) -> CGFloat {
        ceil((text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        ).height)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let area = contentView.bounds.inset(by: UIEdgeInsets(top: 9, left: 28, bottom: 9, right: 28))
        if translationLabel.isHidden {
            lyricLabel.frame = area
        } else {
            let lyricHeight = Self.textHeight(lyricLabel.text ?? "", font: Self.lyricFont, width: area.width)
            lyricLabel.frame = CGRect(x: area.minX, y: area.minY, width: area.width, height: lyricHeight)
            translationLabel.frame = CGRect(x: area.minX, y: lyricLabel.frame.maxY + Self.translationSpacing, width: area.width, height: max(0, area.maxY - lyricLabel.frame.maxY - Self.translationSpacing))
        }
        wordView.frame = lyricLabel.frame
        if let line, let wordTimings {
            wordView.configure(text: line.text, timings: wordTimings, font: Self.lyricFont, alignment: alignment)
        }
    }

    /// A second singer's lines sit on the trailing side, like Music's duets.
    private var alignment: NSTextAlignment {
        isTrailing ? (effectiveUserInterfaceLayoutDirection == .rightToLeft ? .left : .right) : .natural
    }

    /// The line's text on its lines, as drawn: each line's part of it and
    /// where it lies in `lineFrame`. Broken as the label breaks it (no word
    /// left alone at the end), or as the synced words do.
    func textLines() -> [LyricTextLine] {
        guard let line, !line.isInstrumentalGap, lineFrame.width > 0 else { return [] }
        let text = line.text
        // Right to left, the row and the lines don't run alike: one piece.
        guard !text.isEmpty, !LyricTextLine.runsRightToLeft(text) else { return [] }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        if wordTimings == nil { paragraph.lineBreakStrategy = lyricLabel.lineBreakStrategy }
        let storage = NSTextStorage(string: text, attributes: [.font: Self.lyricFont, .paragraphStyle: paragraph])
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: lineFrame.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        var lines: [LyricTextLine] = []
        layoutManager.enumerateLineFragments(forGlyphRange: layoutManager.glyphRange(for: container)) { fragment, used, _, glyphs, _ in
            let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            guard let range = Range(characters, in: text) else { return }
            lines.append(LyricTextLine(range: range, rect: CGRect(x: used.minX, y: fragment.minY, width: used.width, height: fragment.height)))
        }
        return lines
    }

    /// A copy of this line as it shows (as dim, lit as far, its
    /// translation under it), in a box the size of `lineFrame`: what flies
    /// in its place, so it looks the same all the way.
    func replica() -> (view: UIView, cell: TimedLyricsCell)? {
        guard let line, bounds.width > 0 else { return nil }
        let copy = TimedLyricsCell(style: .default, reuseIdentifier: nil)
        copy.isUserInteractionEnabled = false
        copy.frame = CGRect(origin: CGPoint(x: -lineFrame.minX, y: -lineFrame.minY), size: bounds.size)
        copy.configure(line: line, wordTimings: wordTimings, isTrailing: isTrailing,
                       translation: translationLabel.isHidden ? nil : translationLabel.text,
                       isCurrent: isCurrent, isPast: isPast, animated: false)
        copy.layoutIfNeeded()
        // As dim as this one is drawn now (it may be fading).
        copy.lineView.alpha = lineView.layer.presentation().map { CGFloat($0.opacity) } ?? lineView.alpha
        copy.translationLabel.alpha = translationLabel.layer.presentation().map { CGFloat($0.opacity) } ?? translationLabel.alpha
        let box = UIView(frame: CGRect(origin: .zero, size: lineFrame.size))
        box.isUserInteractionEnabled = false
        box.addSubview(copy)
        return (box, copy)
    }

    /// The lyrics moved on from this line: it settles as a sung one.
    func moveOn() {
        guard let line, isCurrent else { return }
        configure(line: line, wordTimings: wordTimings, isTrailing: isTrailing,
                  translation: translationLabel.isHidden ? nil : translationLabel.text,
                  isCurrent: false, isPast: true, animated: true)
    }

    /// Lights the current line's words up to `time` (on the lyrics' clock).
    func updateWords(at time: TimeInterval) {
        guard isCurrent, wordTimings != nil else { return }
        wordView.update(at: time)
    }

    static func displayText(for line: LyricsLine) -> String {
        line.isInstrumentalGap ? gapText : line.text
    }

    /// Alpha (not text color, which UIKit can't animate) carries the highlight,
    /// so the current line fades in smoothly like in Apple Music.
    ///
    /// A line synced word by word lights up as it's sung instead: while
    /// current, its unsung words keep the upcoming lines' dimness, so it
    /// changes without a flash either way.
    func configure(line: LyricsLine, wordTimings: [WordTiming]?, isTrailing: Bool = false, translation: String? = nil, isCurrent: Bool, isPast: Bool, animated: Bool) {
        let isNewLine = self.line?.id != line.id
        let wordTimings = line.isInstrumentalGap ? nil : wordTimings
        if isNewLine || (self.wordTimings == nil) != (wordTimings == nil) {
            lyricLabel.layer.removeAllAnimations()
            wordView.layer.removeAllAnimations()
        }
        self.line = line
        self.wordTimings = wordTimings
        self.isTrailing = isTrailing
        lyricLabel.textAlignment = alignment
        lyricLabel.text = Self.displayText(for: line)
        lyricLabel.isHidden = wordTimings != nil
        wordView.isHidden = wordTimings == nil
        let translation = line.isInstrumentalGap ? nil : translation
        if translationLabel.text != translation || translationLabel.isHidden != (translation == nil) {
            translationLabel.text = translation
            translationLabel.textAlignment = alignment
            translationLabel.isHidden = translation == nil
            setNeedsLayout()
        }
        if let wordTimings {
            wordView.configure(text: line.text, timings: wordTimings, font: Self.lyricFont, alignment: alignment)
        }

        let wasCurrent = self.isCurrent && !isNewLine
        self.isCurrent = isCurrent
        self.isPast = isPast
        let alpha: CGFloat = isCurrent ? 1 : (isPast ? Self.pastAlpha : 0.42)
        // Quieter than the line it translates.
        let translationAlpha = alpha * 0.62
        if animated, translationLabel.alpha != translationAlpha {
            UIView.animate(withDuration: isCurrent ? 0.3 : 0.5, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut]) {
                self.translationLabel.alpha = translationAlpha
            }
        } else {
            translationLabel.alpha = translationAlpha
        }
        let view = lineView
        if wordTimings != nil {
            if isCurrent {
                // Also when the words came after the line turned current:
                // left whole, its unsung words drew nothing.
                if !wasCurrent || !wordView.isSinging { wordView.beginSinging() }
                // Unsung words are as dim as the line was: no fade needed.
                view.layer.removeAllAnimations()
                view.alpha = 1
                return
            }
            wordView.showWhole(animated: animated && wasCurrent)
        }
        guard animated, view.alpha != alpha else {
            view.layer.removeAllAnimations()
            view.alpha = alpha
            return
        }
        UIView.animate(
            withDuration: isCurrent ? 0.3 : 0.5,
            delay: 0,
            options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut],
            animations: { view.alpha = alpha }
        )
    }
}

/// A lyric line lit word by word as it's sung, like Apple Music: each word
/// fills from the left behind a soft edge and glows as it's sung, held
/// notes most. The line is laid out exactly like the label it
/// replaces.
private final class WordSyncedLineView: UIView {
    /// How dim unsung words are: the same as upcoming lines.
    private static let unsungOpacity: Float = 0.42
    /// Held at least this long, a word glows.
    private static let fullBloom: TimeInterval = 1
    /// Room around the glyphs for the glow and accents.
    private static let padding: CGFloat = 8

    private struct Word {
        let container: CALayer
        let unsung: CALayer
        let sung: CALayer
        let fill: CAGradientLayer
        let timing: WordTiming
        /// The soft edge, as a share of the word's width.
        let edge: CGFloat
    }

    private var words: [Word] = []
    private var layoutKey: (text: String, width: CGFloat, timings: [WordTiming], alignment: NSTextAlignment)?
    /// Each word's last drawn progress, so idle frames cost nothing.
    private var drawnProgress: [CGFloat] = []
    private(set) var isSinging = false

    func configure(text: String, timings: [WordTiming], font: UIFont, alignment: NSTextAlignment = .natural) {
        let width = bounds.width
        guard width > 0 else { return }
        if let layoutKey, layoutKey.text == text, layoutKey.width == width, layoutKey.timings == timings, layoutKey.alignment == alignment { return }
        layoutKey = (text, width, timings, alignment)
        build(text: text, timings: timings, font: font, width: width, alignment: alignment)
    }

    private func build(text: String, timings: [WordTiming], font: UIFont, width: CGFloat, alignment: NSTextAlignment) {
        words.forEach { $0.container.removeFromSuperlayer() }
        words = []
        drawnProgress = []

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        let storage = NSTextStorage(string: text, attributes: [.font: font, .foregroundColor: UIColor.white, .paragraphStyle: paragraph])
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        let glyphs = layoutManager.glyphRange(for: container)
        let used = layoutManager.usedRect(for: container)

        // The whole line drawn once; every word shows its own part of it.
        let padding = Self.padding
        let imageSize = CGSize(width: width + padding * 2, height: ceil(used.maxY) + padding * 2)
        let format = UIGraphicsImageRendererFormat.preferred()
        let image = UIGraphicsImageRenderer(size: imageSize, format: format).image { _ in
            layoutManager.drawGlyphs(forGlyphRange: glyphs, at: CGPoint(x: padding, y: padding))
        }
        guard let cgImage = image.cgImage else { return }

        // A word that wraps ("self-/control") is one piece per line, its
        // time shared out by width: as a single box spanning both lines it
        // lit the start of the next line before this one had finished.
        var pieces: [(rect: CGRect, timing: WordTiming)] = []
        let ranges = LyricWords.ranges(in: text)
        for (range, timing) in zip(ranges, timings) {
            let glyphRange = layoutManager.glyphRange(forCharacterRange: NSRange(range, in: text), actualCharacterRange: nil)
            var rects: [CGRect] = []
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, _, _, lineRange, _ in
                let part = NSIntersectionRange(glyphRange, lineRange)
                guard part.length > 0 else { return }
                rects.append(layoutManager.boundingRect(forGlyphRange: part, in: container))
            }
            if rects.isEmpty { rects = [layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)] }
            let total = max(rects.reduce(0) { $0 + $1.width }, 1)
            var start = timing.start
            for rect in rects {
                let end = rect == rects.last ? timing.end : start + (timing.end - timing.start) * rect.width / total
                pieces.append((rect, WordTiming(start: start, end: end)))
                start = end
            }
        }
        for (wordRect, timing) in pieces {
            let rect = wordRect.insetBy(dx: -3, dy: -padding / 2)
            let contentsRect = CGRect(
                x: (rect.minX + padding) / imageSize.width,
                y: (rect.minY + padding) / imageSize.height,
                width: rect.width / imageSize.width,
                height: rect.height / imageSize.height
            )

            let word = CALayer()
            word.frame = rect
            word.shadowColor = UIColor.white.cgColor
            word.shadowOffset = .zero
            word.shadowRadius = 7
            let unsung = CALayer()
            let sung = CALayer()
            for part in [unsung, sung] {
                part.frame = word.bounds
                part.contents = cgImage
                part.contentsRect = contentsRect
                part.contentsScale = image.scale
                word.addSublayer(part)
            }
            let fill = CAGradientLayer()
            fill.frame = word.bounds
            fill.startPoint = CGPoint(x: 0, y: 0.5)
            fill.endPoint = CGPoint(x: 1, y: 0.5)
            fill.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor, UIColor.clear.cgColor]
            layer.addSublayer(word)
            words.append(Word(container: word, unsung: unsung, sung: sung, fill: fill, timing: timing, edge: min(0.6, 16 / max(rect.width, 1))))
        }
        drawnProgress = Array(repeating: -1, count: words.count)
        settleGeneration += 1
        buildSweep()
        if isSinging {
            beginSinging()
        } else {
            showWhole(animated: false)
        }
    }

    /// The line about to be sung: every word unlit, as dim as it was.
    func beginSinging() {
        isSinging = true
        settleGeneration += 1
        withoutAnimations {
            for index in words.indices {
                // A reused cell's fade out of its last line would hide them.
                words[index].unsung.removeAllAnimations()
                words[index].unsung.opacity = Self.unsungOpacity
                draw(index, progress: 0)
            }
        }
    }

    /// Not the current line: all its words alike.
    func showWhole(animated: Bool) {
        isSinging = false
        settleGeneration += 1
        guard animated else {
            withoutAnimations {
                for index in words.indices {
                    words[index].unsung.opacity = 0
                    draw(index, progress: 1, settled: true)
                }
            }
            return
        }
        // The words not lit yet fill up along the fade: masked until then.
        withoutAnimations {
            for index in words.indices where drawnProgress[index] < 1 {
                showFill(of: words[index], masked: true)
            }
        }
        let generation = settleGeneration
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.5)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.settleGeneration == generation else { return }
            self.withoutAnimations {
                for word in self.words { self.showFill(of: word, masked: false) }
            }
        }
        for index in words.indices {
            words[index].unsung.opacity = 0
            draw(index, progress: 1, settled: true, keepsMask: true)
        }
        CATransaction.commit()
    }

    /// Bumped as the line turns current or whole again, or is rebuilt: a
    /// fade's end then knows it's out of date.
    private var settleGeneration = 0

    // MARK: Sweep

    /// The fill runs through the line in one movement: each word starts at
    /// its own time and lasts until the next one starts, and the speed eases
    /// between words instead of jumping, so the fill never stops mid-line
    /// but slows down and speeds up with the singing.
    /// When the fill reaches each word's start (and the line's end): at the
    /// n-th time it's at position n, in words (2.5 is halfway through the
    /// third word).
    private var sweepTimes: [TimeInterval] = []
    /// The fill's speed at each of `sweepTimes`, in words per second.
    private var sweepSlopes: [Double] = []

    private func buildSweep() {
        guard let last = words.last else {
            sweepTimes = []
            sweepSlopes = []
            return
        }
        var times = words.map(\.timing.start) + [max(last.timing.end, last.timing.start + 0.05)]
        for index in times.indices.dropFirst() where times[index] <= times[index - 1] {
            times[index] = times[index - 1] + 0.02
        }
        // Monotone cubic (Fritsch–Carlson): smooth, and never runs backwards.
        let count = times.count
        let secants = (0..<(count - 1)).map { 1 / (times[$0 + 1] - times[$0]) }
        var slopes = [Double](repeating: 0, count: count)
        slopes[0] = secants[0]
        slopes[count - 1] = secants[count - 2]
        for index in 1..<(count - 1) {
            let before = secants[index - 1]
            let after = secants[index]
            // Harmonic mean: a slow word next to a quick one doesn't overshoot.
            slopes[index] = 2 / (1 / before + 1 / after)
        }
        sweepTimes = times
        sweepSlopes = slopes
    }

    /// How far the fill is through the line at `time`, in words.
    private func sweepPosition(at time: TimeInterval) -> Double {
        guard let first = sweepTimes.first, let last = sweepTimes.last else { return 0 }
        if time <= first { return 0 }
        if time >= last { return Double(sweepTimes.count - 1) }
        var low = 0
        var high = sweepTimes.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if sweepTimes[middle] <= time { low = middle } else { high = middle }
        }
        let span = sweepTimes[high] - sweepTimes[low]
        let t = (time - sweepTimes[low]) / span
        let t2 = t * t
        let t3 = t2 * t
        let position = (2 * t3 - 3 * t2 + 1) * Double(low)
            + (t3 - 2 * t2 + t) * span * sweepSlopes[low]
            + (-2 * t3 + 3 * t2) * Double(high)
            + (t3 - t2) * span * sweepSlopes[high]
        return min(max(position, Double(low)), Double(high))
    }

    func update(at time: TimeInterval) {
        if !isSinging { beginSinging() }
        let position = sweepPosition(at: time)
        withoutAnimations {
            for index in words.indices {
                draw(index, progress: CGFloat(min(max(position - Double(index), 0), 1)))
            }
        }
    }

    private func draw(_ index: Int, progress: CGFloat, settled: Bool = false, keepsMask: Bool = false) {
        let key = settled ? 2 : progress
        guard drawnProgress[index] != key else { return }
        drawnProgress[index] = key
        let word = words[index]

        // The lit part's edge sweeps past the word's end, so it ends fully lit.
        let edge = word.edge
        let front = progress * (1 + edge)
        word.fill.locations = [0, NSNumber(value: Double(front - edge)), NSNumber(value: Double(front)), 1]
        if !keepsMask {
            if progress <= 0 {
                // Unlit: nothing of it drawn.
                if !word.sung.isHidden { word.sung.isHidden = true }
            } else {
                showFill(of: word, masked: progress < 1)
            }
        }

        var glow: Float = 0
        if !settled, progress > 0, progress < 1 {
            // Every word glows as it fills, then settles; held notes most.
            let held = sweepTimes.indices.contains(index + 1) ? sweepTimes[index + 1] - sweepTimes[index] : 0
            let strength = 0.55 + 0.45 * min(max(held / Self.fullBloom, 0), 1)
            glow = Float(0.55 * sin(.pi * progress) * strength)
        }
        word.container.shadowOpacity = glow
    }

    /// A mask is an extra drawing pass, every frame anything around it
    /// moves: only a word partly lit wears one; whole, it draws as is.
    private func showFill(of word: Word, masked: Bool) {
        if word.sung.isHidden { word.sung.isHidden = false }
        let mask: CALayer? = masked ? word.fill : nil
        if word.sung.mask !== mask { word.sung.mask = mask }
    }

    private func withoutAnimations(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }
}

private struct PlainLyricsUIKitView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> PlainLyricsTextView {
        var view: PlainLyricsTextView!
        UIView.performWithoutAnimation { view = PlainLyricsTextView() }
        return view
    }

    func updateUIView(_ view: PlainLyricsTextView, context: Context) {
        view.configure(text: text)
    }

}

private final class PlainLyricsTextView: UIView {
    private let textView = UITextView()
    private var renderedText = ""
    private let edgeFadeMask = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true

        textView.backgroundColor = .clear
        textView.isOpaque = false
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.showsVerticalScrollIndicator = false
        textView.contentInsetAdjustmentBehavior = .never
        textView.textContainerInset = UIEdgeInsets(top: 34, left: 23, bottom: 54, right: 23)
        textView.textContainer.lineFragmentPadding = 5
        addSubview(textView)

        edgeFadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        edgeFadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        edgeFadeMask.colors = [
            UIColor.clear.cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor
        ]
        layer.mask = edgeFadeMask
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        textView.frame = bounds
        updateLyricsEdgeFade(edgeFadeMask, bounds: bounds)
    }

    func configure(text: String) {
        guard renderedText != text else { return }
        renderedText = text

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 8
        let content = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: UIFont.systemFont(ofSize: 26, weight: .bold),
                .foregroundColor: UIColor.label.withAlphaComponent(0.92),
                .paragraphStyle: paragraph
            ]
        )
        content.append(NSAttributedString(
            string: "\n\nThe associated LRC file is not synced.",
            attributes: [
                .font: UIFont.systemFont(ofSize: 13, weight: .semibold),
                .foregroundColor: UIColor.label.withAlphaComponent(0.42)
            ]
        ))
        textView.attributedText = content
    }
}

private func updateLyricsEdgeFade(_ mask: CAGradientLayer, bounds: CGRect) {
    guard bounds.height > 0 else { return }
    let topFade = min(42 / bounds.height, 0.16)
    let bottomFade = max(topFade, 1 - min(62 / bounds.height, 0.2))

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    mask.frame = CGRect(origin: .zero, size: bounds.size)
    mask.locations = [0, NSNumber(value: Double(topFade)), NSNumber(value: Double(bottomFade)), 1]
    CATransaction.commit()
}

struct TintedSpinner: UIViewRepresentable {
    let color: UIColor

    func makeUIView(context: Context) -> UIActivityIndicatorView {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = color
        spinner.startAnimating()
        return spinner
    }

    func updateUIView(_ uiView: UIActivityIndicatorView, context: Context) {
        uiView.color = color
    }
}

/// The line under the title, flown into the lyrics as they open: a copy
/// takes the line's place at once, then grows into the lyrics' current
/// line while the others fade in around it.
@MainActor
final class LyricPreviewFlight: ObservableObject {
    static let shared = LyricPreviewFlight()

    /// The preview line hides while its copy flies.
    @Published private(set) var hidesPreview = false

    private let anchors = NSHashTable<LyricPreviewAnchorView>.weakObjects()
    private weak var latestAnchor: LyricPreviewAnchorView?
    private var flight: Flight?

    final class Flight {
        let text: String
        let window: UIWindow
        let copy: UILabel
        /// Landing: the text in its row, cut at the line's first line.
        var pieces: UIView?
        let startedAt = CACurrentMediaTime()
        var isLanding = false
        /// Landing: hands over to the real line, once.
        var reveal: (() -> Void)?
        /// Landing: the copies, and what moves them with their line.
        var carrier: UIView?
        var line: UIView?
        var tracker: CADisplayLink?
        var animator: UIViewPropertyAnimator?

        init(text: String, window: UIWindow, copy: UILabel) {
            self.text = text
            self.window = window
            self.copy = copy
        }
    }

    /// The preview's font (`NowPlayingLyricPreview.font`).
    private static var previewFont: UIFont {
        .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .semibold)
    }

    fileprivate func register(_ anchor: LyricPreviewAnchorView) {
        anchors.add(anchor)
        latestAnchor = anchor
    }

    /// A flight waits for lyrics to land in.
    var isWaiting: Bool { flight.map { !$0.isLanding } ?? false }

    /// Just before the lyrics open: the line's copy takes its place.
    func arm() {
        cancel(animated: false)
        cancelReturn(animated: false)
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let shown = [latestAnchor].compactMap { $0 } + anchors.allObjects
        guard let anchor = shown.first(where: \.isShown), let window = anchor.window, !anchor.text.isEmpty else { return }
        let frame = anchor.convert(anchor.bounds, to: window)
        let font = Self.previewFont
        let copy = UILabel()
        copy.text = anchor.text
        copy.font = font
        copy.textColor = .white
        copy.lineBreakMode = .byTruncatingTail
        copy.isUserInteractionEnabled = false
        copy.frame = CGRect(x: frame.minX, y: frame.midY - ceil(font.lineHeight) / 2, width: frame.width, height: ceil(font.lineHeight))
        window.addSubview(copy)
        let flight = Flight(text: anchor.text, window: window, copy: copy)
        self.flight = flight
        hidesPreview = true
        // Nothing came to take it (the lyrics are plain, or didn't open):
        // the copy fades away and the line comes back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self, weak flight] in
            guard let self, let flight, self.flight === flight, !flight.isLanding else { return }
            self.cancel(animated: true)
        }
    }

    /// The lyrics showing in `window`, their current line `text`: the
    /// flight, if it is that line's. Another line: the copy fades away.
    func take(text: String?, in window: UIWindow?) -> Flight? {
        guard let flight, !flight.isLanding, flight.window === window else { return nil }
        guard let text, flight.text == text, CACurrentMediaTime() - flight.startedAt < 1.2 else {
            cancel(animated: true)
            return nil
        }
        flight.isLanding = true
        return flight
    }

    /// Lands the copy on `target` (the line's frame in the window, set in
    /// `font`), turning into `replica` (the line as it shows), then hands
    /// over to the real line (`reveal`). The lyrics
    /// unfold from the copy's place (`unfold` sets them there, drawn small,
    /// and returns what grows them into place) and the copy rides on their
    /// line, as `follow` tells where it shows: growing along, it never
    /// crosses the other lines. A line the lyrics set on more than one
    /// line (`lines`) keeps to its first as it grows, the rest showing
    /// below in place.
    func land(_ flight: Flight, on target: CGRect, font: UIFont, replica: UIView, lines: [LyricTextLine],
              unfold: (_ origin: CGPoint, _ scale: CGFloat) -> () -> Void,
              follow: @escaping () -> CGRect?, reveal: @escaping () -> Void) {
        let copy = flight.copy
        let window = flight.window
        let scale = copy.font.pointSize / font.pointSize
        flight.reveal = reveal
        // The line's origin, drawn small, for its first line to lie on the copy's.
        let start = CGPoint(x: copy.frame.minX, y: copy.frame.midY - scale * font.lineHeight / 2)
        let grows = unfold(start, scale)

        // The copy and the line as they end up; the carrier draws them
        // where (and as large as) the line shows.
        let carrier = UIView(frame: window.bounds)
        carrier.isUserInteractionEnabled = false
        window.insertSubview(carrier, belowSubview: copy)
        carrier.addSubview(copy)
        flight.carrier = carrier
        let grow = 1 / scale
        copy.transform = CGAffineTransform(scaleX: grow, y: grow)
        copy.center = CGPoint(x: target.minX + grow * copy.bounds.width / 2, y: target.minY + font.lineHeight / 2)

        // The copy's text in its row, cut off as the copy shows it: growing,
        // it's cut at the lyrics' first line's end instead, rather than
        // running off the side.
        let pieces = LyricFlightText(text: flight.text, font: copy.font, lines: lines,
                                     scale: scale, rowWidth: copy.bounds.width)
        pieces.showRow()
        pieces.place(at: CGPoint(x: target.minX, y: target.minY + font.lineHeight / 2 - grow * pieces.rowHeight / 2), scale: grow)
        carrier.insertSubview(pieces, belowSubview: copy)
        flight.pieces = pieces

        let line = replica
        line.frame = target
        let shown = Self.splitFade(line, at: lines.first?.rect.maxY ?? font.lineHeight)
        shown.first.alpha = 0
        shown.rest.alpha = 0
        carrier.insertSubview(line, belowSubview: pieces)
        flight.line = line

        let center = CGPoint(x: carrier.bounds.midX, y: carrier.bounds.midY)
        carrier.transform = Self.placing(target, at: start, scale: scale, center: center)
        // The line is read as it shows now, the carrier drawn a frame later:
        // it's carried that far ahead at the line's pace, or it trails it.
        var last: (frame: CGRect, time: CFTimeInterval)?
        var ticks = 0
        let tracker = CADisplayLink(target: FlightTracker { [weak carrier] link in
            ticks += 1
            // The first frame draws the start, as placed.
            guard ticks > 1, let carrier, let seen = follow(), seen.width > 0 else { return }
            let now = CACurrentMediaTime()
            var origin = seen.origin
            var size = seen.width
            if let last, now > last.time {
                let ahead = max(0, link.targetTimestamp - now) / (now - last.time)
                origin.x += (seen.minX - last.frame.minX) * ahead
                origin.y += (seen.minY - last.frame.minY) * ahead
                size += (seen.width - last.frame.width) * ahead
            }
            last = (seen, now)
            let placed = Self.placing(target, at: origin, scale: size / target.width, center: center)
            if carrier.transform != placed { carrier.transform = placed }
        }, selector: #selector(FlightTracker.tick))
        // At the screen's own rate: at 60 Hz the copy stepped every other
        // frame beside lyrics moving at 120.
        tracker.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        tracker.add(to: .main, forMode: .common)
        flight.tracker = tracker

        let animator = UIViewPropertyAnimator(duration: 0.66, timingParameters: UISpringTimingParameters(dampingRatio: 0.9))
        animator.addAnimations(grows)
        animator.addAnimations { pieces.showLines() }
        // The row's cut-off end gives way to the rest of the text.
        UIView.animate(withDuration: 0.1, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            copy.alpha = 0
        }
        // The row turns into the lyrics' first line; what it leaves out past
        // that line's end shows on the lines below, where it stays.
        UIView.animate(withDuration: 0.3, delay: 0.04, options: [.curveEaseInOut, .allowUserInteraction]) {
            pieces.firstLine.alpha = 0
            pieces.otherLines.forEach { $0.alpha = 0 }
            shown.first.alpha = 1
        }
        UIView.animate(withDuration: 0.34, delay: 0.1, options: [.curveEaseInOut, .allowUserInteraction]) {
            shown.rest.alpha = 1
        }
        animator.addCompletion { [weak self] _ in
            // The copy is drawn as the line: swapped at once.
            self?.finish(flight, fade: 0)
        }
        flight.animator = animator
        animator.startAnimation()
    }

    /// Masks `view` in two parts, its first line (down to `split`) and the
    /// rest: each shows as much as its part's alpha.
    fileprivate static func splitFade(_ view: UIView, at split: CGFloat) -> (first: UIView, rest: UIView) {
        let margin: CGFloat = 240
        let mask = UIView(frame: view.bounds.insetBy(dx: -margin, dy: -margin))
        let first = UIView(frame: CGRect(x: 0, y: 0, width: mask.bounds.width, height: margin + split))
        let rest = UIView(frame: CGRect(x: 0, y: margin + split, width: mask.bounds.width,
                                        height: max(0, mask.bounds.height - margin - split)))
        for part in [first, rest] {
            part.backgroundColor = .black
            mask.addSubview(part)
        }
        view.mask = mask
        return (first, rest)
    }

    /// The transform that draws `rect` with its origin at `point`, `scale`
    /// times as large, for a view whose center is `center`.
    fileprivate static func placing(_ rect: CGRect, at point: CGPoint, scale: CGFloat, center: CGPoint) -> CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                          tx: point.x - center.x - scale * (rect.minX - center.x),
                          ty: point.y - center.y - scale * (rect.minY - center.y))
    }

    // MARK: Back under the title

    /// The lyrics showing, whose line flies back as they close.
    private weak var shownLyrics: TimedLyricsTableView?
    private var returning: Return?

    private final class Return {
        let text: String
        let window: UIWindow
        let line: UIView
        /// The line's text on its lines in the lyrics.
        let lines: [LyricTextLine]
        /// Flying: the text in its row, cut at the line's first line.
        var pieces: UIView?
        weak var lyrics: TimedLyricsTableView?
        var animator: UIViewPropertyAnimator?
        /// Flying: the copies, and what moves them with the line under the title.
        var carrier: UIView?
        var tracker: CADisplayLink?

        init(text: String, window: UIWindow, line: UIView, lines: [LyricTextLine], lyrics: TimedLyricsTableView) {
            self.text = text
            self.window = window
            self.line = line
            self.lines = lines
            self.lyrics = lyrics
        }
    }

    fileprivate func lyricsShown(_ lyrics: TimedLyricsTableView) {
        shownLyrics = lyrics
        cancelReturn(animated: false)
    }

    /// Just before the lyrics close: their current line takes off, to
    /// shrink back into the line under the title once it shows.
    func armReturn() {
        cancel(animated: false)
        cancelReturn(animated: false)
        guard !UIAccessibility.isReduceMotionEnabled, let lyrics = shownLyrics, let window = lyrics.window,
              let source = lyrics.lineForReturn() else { return }
        // The line as it shows, lit as far.
        let line = source.replica
        line.frame = source.frame
        window.addSubview(line)

        let flight = Return(text: source.text, window: window, line: line, lines: source.lines, lyrics: lyrics)
        returning = flight
        hidesPreview = true
        awaitAnchor(for: flight, attempt: 0)
    }

    /// The line under the title shows (laid out) a frame or two later.
    private func awaitAnchor(for flight: Return, attempt: Int) {
        guard returning === flight else { return }
        let shown = ([latestAnchor].compactMap { $0 } + anchors.allObjects).filter {
            $0.window === flight.window && $0.bounds.width > 4 && !$0.isInHiddenTree
        }
        if let anchor = shown.first(where: { $0.text == flight.text }) {
            return fly(flight, to: anchor)
        }
        // Another line, or none coming: the line fades with the lyrics.
        guard shown.isEmpty, attempt < 8 else { return cancelReturn(animated: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 60) { [weak self] in
            self?.awaitAnchor(for: flight, attempt: attempt + 1)
        }
    }

    /// Where `view` shows in `window` now (sliding in, say).
    private static func seenFrame(of view: UIView, in window: UIWindow) -> CGRect {
        guard let layer = view.layer.presentation(), let base = window.layer.presentation() else {
            return view.convert(view.bounds, to: window)
        }
        return layer.convert(view.bounds, to: base)
    }

    private func fly(_ flight: Return, to anchorView: LyricPreviewAnchorView) {
        let window = flight.window
        let line = flight.line
        let anchor = Self.seenFrame(of: anchorView, in: window)
        let font = TimedLyricsCell.lyricFont
        let previewFont = Self.previewFont
        let scale = previewFont.pointSize / font.pointSize
        let height = ceil(previewFont.lineHeight)
        let textWidth = ceil((flight.text as NSString).size(withAttributes: [.font: previewFont]).width)
        // As wide as the line under the title is laid out (drawn a touch
        // smaller while the cover side settles, it would cut the text).
        let end = CGRect(x: anchor.minX, y: anchor.midY - height / 2,
                         width: min(textWidth, ceil(anchorView.bounds.width)), height: height)
        // The text starts as large as the line, in a row cut at its first
        // line's end: shrinking, the row shows the rest of it, as far as
        // the line under the title does.
        let grow = 1 / scale
        let copy = LyricFlightText(text: flight.text, font: previewFont, lines: flight.lines,
                                   scale: scale, rowWidth: end.width)
        copy.showLines()
        copy.place(at: CGPoint(x: line.frame.minX, y: line.frame.minY + font.lineHeight / 2 - grow * copy.rowHeight / 2), scale: grow)
        copy.firstLine.alpha = 0
        copy.otherLines.forEach { $0.alpha = 0 }
        flight.pieces = copy
        let shown = Self.splitFade(line, at: flight.lines.first?.rect.maxY ?? font.lineHeight)
        // Where the line's origin ends, drawn small.
        let origin = CGPoint(x: end.minX, y: end.midY - scale * font.lineHeight / 2)
        let folds = flight.lyrics?.fold(to: origin, scale: scale) ?? {}

        // The line under the title may still be moving into place (the
        // cover side sliding back): the copies ride along with it.
        let carrier = UIView(frame: window.bounds)
        carrier.isUserInteractionEnabled = false
        window.addSubview(carrier)
        carrier.addSubview(line)
        carrier.addSubview(copy)
        flight.carrier = carrier
        var last: (origin: CGPoint, time: CFTimeInterval)?
        let tracker = CADisplayLink(target: FlightTracker { [weak anchorView, weak carrier] link in
            guard let anchorView, let carrier, anchorView.window === window,
                  !anchorView.layer.hasPendingAnimation else { return }
            let seen = Self.seenFrame(of: anchorView, in: window).origin
            let now = CACurrentMediaTime()
            var shift = CGPoint(x: seen.x - anchor.minX, y: seen.y - anchor.minY)
            if let last, now > last.time {
                let ahead = max(0, link.targetTimestamp - now) / (now - last.time)
                shift.x += (seen.x - last.origin.x) * ahead
                shift.y += (seen.y - last.origin.y) * ahead
            }
            last = (seen, now)
            let moved = CGAffineTransform(translationX: shift.x, y: shift.y)
            if carrier.transform != moved { carrier.transform = moved }
        }, selector: #selector(FlightTracker.tick))
        // At the screen's own rate: at 60 Hz the copy stepped every other
        // frame beside lyrics moving at 120.
        tracker.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        tracker.add(to: .main, forMode: .common)
        flight.tracker = tracker

        let animator = UIViewPropertyAnimator(duration: 0.6, timingParameters: UISpringTimingParameters(dampingRatio: 0.92))
        let size = line.bounds.size
        animator.addAnimations {
            folds()
            copy.showRow()
            copy.place(at: end.origin, scale: 1)
            line.transform = CGAffineTransform(scaleX: scale, y: scale)
            line.center = CGPoint(x: origin.x + scale * size.width / 2, y: origin.y + scale * size.height / 2)
        }
        // The other lines fade where they are; the first turns into the
        // row, which takes back the rest of the text as it shrinks.
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            shown.rest.alpha = 0
        }
        UIView.animate(withDuration: 0.26, delay: 0.04, options: [.curveEaseInOut, .allowUserInteraction]) {
            shown.first.alpha = 0
            copy.firstLine.alpha = 1
            copy.otherLines.forEach { $0.alpha = 1 }
        }
        animator.addCompletion { [weak self] _ in
            guard let self, self.returning === flight else { return }
            self.returning = nil
            // The line under the title takes over where the copy landed.
            self.hidesPreview = false
            line.removeFromSuperview()
            UIView.animate(withDuration: 0.14, delay: 0.02, options: [.curveEaseOut, .allowUserInteraction]) {
                copy.alpha = 0
            } completion: { _ in
                flight.tracker?.invalidate()
                flight.tracker = nil
                carrier.removeFromSuperview()
            }
        }
        flight.animator = animator
        animator.startAnimation()
    }

    private func cancelReturn(animated: Bool) {
        guard let flight = returning else { return }
        returning = nil
        hidesPreview = false
        flight.animator?.stopAnimation(true)
        let views = [flight.line, flight.pieces].compactMap { $0 }
        let done = {
            flight.tracker?.invalidate()
            flight.tracker = nil
            views.forEach { $0.removeFromSuperview() }
            flight.carrier?.removeFromSuperview()
        }
        guard animated else { return done() }
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]) {
            views.forEach { $0.alpha = 0 }
        } completion: { _ in
            done()
        }
    }

    /// The lyrics moved on before the copy landed. On to the next line,
    /// the copy lands all the same, dimming as its line does: the real
    /// line shows where and as the copy ends up. Further (a seek), the
    /// line shows at once and the copy fades over it.
    func handOver(followsOn: Bool) {
        guard let flight, flight.isLanding else { return }
        // On to the next line, the copy (settling as its line) lands all
        // the same.
        guard followsOn else { return finish(flight, fade: 0.25) }
    }

    private func finish(_ flight: Flight, fade: TimeInterval) {
        if let reveal = flight.reveal {
            flight.reveal = nil
            reveal()
            let line = flight.line
            let done = {
                flight.tracker?.invalidate()
                flight.tracker = nil
                flight.carrier?.removeFromSuperview()
                flight.copy.removeFromSuperview()
            }
            if fade > 0 {
                UIView.animate(withDuration: fade, delay: 0, options: [.curveEaseInOut, .allowUserInteraction, .beginFromCurrentState]) {
                    line?.alpha = 0
                    flight.copy.alpha = 0
                    flight.pieces?.alpha = 0
                } completion: { _ in done() }
            } else {
                done()
            }
        }
        guard self.flight === flight else { return }
        self.flight = nil
        hidesPreview = false
    }

    func cancel(animated: Bool) {
        guard let flight else { return }
        self.flight = nil
        hidesPreview = false
        let copy = flight.copy
        guard animated else { return copy.removeFromSuperview() }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            copy.alpha = 0
        } completion: { _ in
            copy.removeFromSuperview()
        }
    }
}

private extension CALayer {
    /// An animation moving it or a layer above it is set to begin a frame
    /// later: till then, it shows where that animation ends.
    var hasPendingAnimation: Bool {
        var layer: CALayer? = self
        while let current = layer {
            if let keys = current.animationKeys(), !keys.isEmpty {
                let now = current.convertTime(CACurrentMediaTime(), from: nil)
                for key in keys {
                    guard let animation = current.animation(forKey: key) as? CAPropertyAnimation,
                          animation.beginTime > now,
                          let path = animation.keyPath, Self.movingKeyPaths.contains(where: path.hasPrefix) else { continue }
                    return true
                }
            }
            layer = current.superlayer
        }
        return false
    }

    static let movingKeyPaths = ["transform", "position", "bounds", "anchorPoint", "sublayerTransform"]
}

/// A line of a lyric as laid out: its part of the text, and where it's drawn.
struct LyricTextLine {
    let range: Range<String.Index>
    let rect: CGRect

    /// Its first letter is written right to left.
    static func runsRightToLeft(_ text: String) -> Bool {
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: return true
            default: return false
            }
        }
        return false
    }
}

/// The flying line's text in the preview's font, one piece per line it
/// takes in the lyrics, drawn as large by its owner's scale. It keeps to
/// one row: under the title it's cut off at the row's width, as there; on
/// the lyrics' line, at its first line's end. Growing, what goes past that
/// gives way at the edge (to the lines below, in place) rather than
/// running off the side or moving around.
private final class LyricFlightText: UIView {
    private let pieces: [UILabel]
    private let rowFrames: [CGRect]
    /// On the lyrics' line, where the row starts (the line's alignment).
    private let lineShift: CGFloat
    private let edge = EdgeMask()
    private let rowCut: (x: CGFloat, fade: CGFloat)
    private let lineCut: (x: CGFloat, fade: CGFloat)
    let rowHeight: CGFloat

    var firstLine: UIView { pieces[0] }
    var otherLines: [UIView] { Array(pieces.dropFirst()) }

    /// `lines`: the text's lines in the lyrics, drawn `1 / scale` times as
    /// large as here (none: the text in one piece). `rowWidth`: how much of
    /// the row shows under the title.
    init(text: String, font: UIFont, lines: [LyricTextLine], scale: CGFloat, rowWidth: CGFloat) {
        let height = ceil(font.lineHeight)
        rowHeight = height
        let parts = lines.isEmpty ? [LyricTextLine(range: text.startIndex..<text.endIndex, rect: .zero)] : lines
        var labels: [UILabel] = []
        var row: [CGRect] = []
        for part in parts {
            var piece = String(text[part.range])
            while piece.last?.isWhitespace == true { piece.removeLast() }
            let width = ceil((piece as NSString).size(withAttributes: [.font: font]).width) + 2
            let start = (String(text[..<part.range.lowerBound]) as NSString).size(withAttributes: [.font: font]).width
            row.append(CGRect(x: start, y: 0, width: width, height: height))
            let label = UILabel()
            label.text = piece
            label.font = font
            label.textColor = .white
            label.lineBreakMode = .byClipping
            labels.append(label)
        }
        pieces = labels
        rowFrames = row
        lineShift = (lines.first?.rect.minX ?? 0) * scale
        let textWidth = row.map(\.maxX).max() ?? 0
        // Under the title, cut off as there: fading out over its last points.
        let fade: CGFloat = 14
        rowCut = textWidth > rowWidth + 1 && rowWidth > fade * 2 ? (rowWidth - fade, fade) : (textWidth + 40, 1)
        // On the lyrics' line, cut in the gap after its first line's last
        // word (a label's glyphs end 2 points short of it): the next word
        // doesn't show at all.
        if row.count > 1 {
            let end = row[0].maxX - 1.5
            lineCut = (lineShift + end, max(1, row[1].minX - end - 0.5))
        } else {
            lineCut = (lineShift + textWidth + 40, 1)
        }
        super.init(frame: CGRect(x: 0, y: 0, width: textWidth, height: height))
        isUserInteractionEnabled = false
        labels.forEach(addSubview)
        edge.frame = bounds
        mask = edge
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showRow() {
        zip(pieces, rowFrames).forEach { $0.frame = $1 }
        edge.cut(at: rowCut.x, fade: rowCut.fade)
    }

    func showLines() {
        zip(pieces, rowFrames).forEach { $0.frame = $1.offsetBy(dx: lineShift, dy: 0) }
        edge.cut(at: lineCut.x, fade: lineCut.fade)
    }

    /// Drawn `scale` times as large, its top left at `point`.
    func place(at point: CGPoint, scale: CGFloat) {
        transform = CGAffineTransform(scaleX: scale, y: scale)
        center = CGPoint(x: point.x + scale * bounds.width / 2, y: point.y + scale * bounds.height / 2)
    }

    /// What shows of the text: all of it up to a point, then fading out.
    private final class EdgeMask: UIView {
        private let solid = UIView()
        private let fading = FadingView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            solid.backgroundColor = .black
            addSubview(solid)
            addSubview(fading)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func cut(at x: CGFloat, fade: CGFloat) {
            let pad: CGFloat = 8
            let top = -bounds.height
            let height = bounds.height * 3
            solid.frame = CGRect(x: -pad, y: top, width: max(0, x + pad), height: height)
            fading.frame = CGRect(x: x, y: top, width: fade, height: height)
        }
    }

    private final class FadingView: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }

        override init(frame: CGRect) {
            super.init(frame: frame)
            let gradient = layer as! CAGradientLayer
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.colors = [UIColor.black.cgColor, UIColor.clear.cgColor]
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

/// A display link's target that doesn't keep its owner alive.
@MainActor
private final class FlightTracker: NSObject {
    private let action: (CADisplayLink) -> Void
    init(_ action: @escaping (CADisplayLink) -> Void) { self.action = action }
    @objc func tick(_ link: CADisplayLink) { action(link) }
}

/// Where the preview line is drawn, and what it says.
final class LyricPreviewAnchorView: UIView {
    var text = ""

    /// On screen and showing: no hidden or faded view above it.
    var isShown: Bool {
        bounds.width > 4 && alphaOnScreen > 0.5
    }
}

private extension UIView {
    /// It or a view above it is hidden.
    var isInHiddenTree: Bool {
        var view: UIView? = self
        while let current = view {
            if current.isHidden { return true }
            view = current.superview
        }
        return false
    }

    /// How much of it shows: its alpha times its superviews' (none hidden),
    /// 0 out of a window.
    var alphaOnScreen: CGFloat {
        guard window != nil else { return 0 }
        var alpha: CGFloat = 1
        var view: UIView? = self
        while let current = view {
            if current.isHidden { return 0 }
            alpha *= current.alpha
            view = current.superview
        }
        return alpha
    }
}

struct LyricPreviewAnchor: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> LyricPreviewAnchorView {
        let view = LyricPreviewAnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        LyricPreviewFlight.shared.register(view)
        return view
    }

    func updateUIView(_ view: LyricPreviewAnchorView, context: Context) {
        view.text = text
    }
}


/// The frame rate of what follows the music, lowered as the phone warms:
/// smooth when it's cool, easier on it when it gets hot.
@MainActor
enum ThermalFrameRate {
    static var range: CAFrameRateRange {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        case .fair: CAFrameRateRange(minimum: 60, maximum: 80, preferred: 80)
        case .serious: CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        default: CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        }
    }

    private static let links = NSHashTable<CADisplayLink>.weakObjects()
    private static var observer: NSObjectProtocol?

    /// Keeps the link's rate in step with the phone's temperature.
    static func follow(_ link: CADisplayLink) {
        links.add(link)
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                for link in links.allObjects { link.preferredFrameRateRange = range }
            }
        }
    }
}
