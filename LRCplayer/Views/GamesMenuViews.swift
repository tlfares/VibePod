import AVFoundation
#if targetEnvironment(macCatalyst)
import CoreAudio
#endif
import NaturalLanguage
import Speech
import Synchronization
import SwiftUI
import UIKit

/// A game the user asked to start from the Games menu.
enum GameLaunch {
    case coversSnake(title: String, songs: [Song])
    case guessLyrics([Song])
    case whatSong([Song], snippetDuration: TimeInterval, difficulty: WhatSongDifficulty)
    case whoSings([Song], difficulty: WhatSongDifficulty)
}

/// The Games tab: the same menu as in Settings.
struct GamesTabView: View {
    @EnvironmentObject private var libraryVM: LibraryViewModel
    // Actions only: observing the router re-ran this on every navigation.
    @Environment(\.appServices) private var appServices
    private var router: AppRouter { appServices.router }

    var body: some View {
        // Mashups are made of songs already there.
        GamesMenu(songs: libraryVM.songs.filter { !$0.isMade }) { router.launchGame?($0) }
            // Counted again when the library changes.
            .id(libraryVM.songs.count)
            .ignoresSafeArea()
    }
}

private struct GamesMenu: UIViewControllerRepresentable {
    let songs: [Song]
    let onLaunch: (GameLaunch) -> Void

    func makeUIViewController(context: Context) -> LibraryGamesViewController {
        // In a page: its glow shows through.
        let controller = LibraryGamesViewController(songs: songs, glows: false, onLaunch: onLaunch)
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ controller: LibraryGamesViewController, context: Context) {}
}

/// Games menu, in Settings and as the Games tab.
final class LibraryGamesViewController: UIViewController {
    enum Game: CaseIterable, Identifiable {
        case coversSnake
        case guessLyrics
        case whatSong
        case whoSings
        case musicTiles

        var id: Self { self }

        var title: String {
            switch self {
            case .coversSnake: String(localized: "Covers Snake")
            case .guessLyrics: String(localized: "What Comes Next?")
            case .whatSong: String(localized: "What Song Is That?")
            case .whoSings: String(localized: "Who Sings This?")
            case .musicTiles: String(localized: "Music Tiles")
            }
        }

        var tagline: String {
            switch self {
            case .coversSnake: String(localized: "Eat the covers, grow longer.")
            case .guessLyrics: String(localized: "Finish the line being sung.")
            case .whatSong: String(localized: "Name the song from a snippet.")
            case .whoSings: String(localized: "Name the artist from the lyrics.")
            case .musicTiles: String(localized: "Tap the tiles to the beat.")
            }
        }

        var systemImage: String {
            switch self {
            case .coversSnake: "square.grid.3x3.fill"
            case .guessLyrics: "text.quote"
            case .whatSong: "waveform"
            case .whoSings: "music.mic"
            case .musicTiles: "pianokeys"
            }
        }

        var color: Color {
            switch self {
            case .coversSnake: AppTint.green.color
            case .guessLyrics: AppTint.orange.color
            case .whatSong: AppTint.purple.color
            case .whoSings: AppTint.red.color
            case .musicTiles: AppTint.blue.color
            }
        }

        var hasFilter: Bool { self == .guessLyrics || self == .whatSong || self == .whoSings }
    }

    /// Counted once (in the background): filtering the whole library on
    /// every render made the menu stutter.
    final class Counts: ObservableObject {
        @Published var synced: [Song]?
        @Published var playable: [Song]?
        /// Songs with a file on disk (Music Tiles, the Playground).
        @Published var decodable: [Song]?
        /// Songs with lyrics, synced or not (Who Sings This?).
        @Published var lyrical: [Song]?
        var lyricalArtists = 0
    }

    private let songs: [Song]
    private let glows: Bool
    private let onLaunch: (GameLaunch) -> Void
    private let counts = Counts()
    private var syncedSongs: [Song]? { counts.synced }
    private var playableSongs: [Song]? { counts.playable }

    /// `glows`: the page's own glow, as on Home and in Settings (the Games
    /// tab's page has one already).
    init(songs: [Song], glows: Bool = true, onLaunch: @escaping (GameLaunch) -> Void) {
        self.songs = songs
        self.glows = glows
        self.onLaunch = onLaunch
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    private static weak var current: LibraryGamesViewController?

    /// A game (or its setup) is on screen: games own the playback.
    static var isGameOnScreen: Bool { current?.presentedViewController != nil }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        adoptBoardScrollView()
    }

    /// The large title collapses and the page scrolls clear of the bar once
    /// UIKit watches the board's scroll view, which SwiftUI puts in after the
    /// first layout: looked for again until it's there.
    private func adoptBoardScrollView(attempt: Int = 0) {
        adoptMainScrollView()
        guard contentScrollView(for: .top) == nil, attempt < 20 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.adoptBoardScrollView(attempt: attempt + 1)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Self.current = self
        title = String(localized: "Games")
        navigationItem.largeTitleDisplayMode = .always
        view.backgroundColor = .pageBackground

        if glows {
            let glow = UIHostingController(rootView: CoverGlow())
            glow.view.backgroundColor = .clear
            glow.view.isUserInteractionEnabled = false
            addChild(glow)
            glow.view.frame = view.bounds
            glow.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(glow.view)
            glow.didMove(toParent: self)
        }

        let board = UIHostingController(rootView: GamesBoard(
            songCount: songs.count,
            counts: counts,
            onPlay: { [weak self] in self?.start($0) },
            onFilter: { [weak self] in self?.presentFilter(for: $0) },
            onPlayground: { [weak self] in self?.presentPlayground($0) }
        ).tint(AppTint.gamesColor))
        board.view.backgroundColor = .clear
        addChild(board)
        board.view.frame = view.bounds
        board.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(board.view)
        board.didMove(toParent: self)

        let songs = songs
        let counts = counts
        Task {
            let (synced, playable, decodable, lyrical) = await Task.detached(priority: .userInitiated) {
                (songs.filter { $0.lyricsKind == .synced }, songs.filter { $0.isExcerptPlayable }, songs.filter { $0.hasDecodableAudio }, songs.filter { $0.lyricsKind != .none })
            }.value
            counts.lyricalArtists = WhoSingsSettings.artistCount(lyrical)
            withAnimation(.smooth) {
                counts.lyrical = lyrical
                counts.synced = synced
                counts.playable = playable
                counts.decodable = decodable
            }
        }
    }

    private func start(_ game: Game) {
        switch game {
        case .coversSnake:
            onLaunch(.coversSnake(title: String(localized: "Full Library"), songs: songs))
        case .guessLyrics:
            guard let synced = syncedSongs, !synced.isEmpty else { return }
            onLaunch(.guessLyrics(synced))
        case .whatSong:
            guard let playable = playableSongs, playable.count >= 2 else { return }
            onLaunch(.whatSong(
                playable,
                snippetDuration: WhatSongSettings.savedSnippetDuration(),
                difficulty: WhatSongSettings.savedDifficulty()
            ))
        case .whoSings:
            guard let lyrical = counts.lyrical, counts.lyricalArtists >= WhoSingsSettings.minimumArtists else { return }
            onLaunch(.whoSings(lyrical, difficulty: WhoSingsSettings.savedDifficulty()))
        case .musicTiles:
            guard let playable = counts.decodable, !playable.isEmpty else { return }
            // Played over the picker, which is still there when the game
            // closes: no trip back through the Home screen.
            weak var picker: UIViewController?
            let host = UIHostingController(rootView: MusicTilesPickerView(songs: playable, onCancel: {
                picker?.dismiss(animated: true)
            }, onStart: { song, difficulty in
                let session = MusicTilesSession(song: song, difficulty: difficulty)
                let game = UIHostingController(rootView: MusicTilesGameView(session: session, playerVM: AppModel.shared.playerVM) {
                    picker?.dismiss(animated: true)
                }
                .portraitLocked())
                game.modalPresentationStyle = .fullScreen
                picker?.present(game, animated: true)
            })
            // The cover flow on artist pages needs it; its router leads
            // nowhere from here.
            .environment(\.appServicesStorage, AppServices(libraryVM: AppModel.shared.libraryVM, playerVM: AppModel.shared.playerVM, router: AppRouter(), importService: AppModel.shared.importService))
            .environmentObject(AppModel.shared.libraryVM))
            picker = host
            host.sheetPresentationController?.prefersGrabberVisible = true
            host.sheetPresentationController?.detents = [.large()]
            present(host, animated: true)
        }
    }

    private func presentPlayground(_ mode: PlaygroundMode) {
        let songs: [Song]
        switch mode {
        case .aCappella:
            guard let playable = counts.decodable else { return }
            songs = playable
        case .echoes:
            guard let lyrical = counts.lyrical else { return }
            songs = lyrical
        case .remix:
            guard let playable = counts.decodable else { return }
            songs = playable
        case .mashup:
            guard let playable = counts.decodable, playable.count >= 2 else { return }
            songs = playable
        }
        let host = UIHostingController(rootView: PlaygroundView(mode: mode, songs: songs, onClose: { [weak self] in
            self?.dismiss(animated: true)
        }).tint(AppTint.gamesColor)
            .environment(\.appServicesStorage, AppServices(libraryVM: AppModel.shared.libraryVM, playerVM: AppModel.shared.playerVM, router: AppRouter(), importService: AppModel.shared.importService))
            .environmentObject(AppModel.shared.libraryVM))
        if mode == .mashup || mode == .remix {
            // A stage of its own, like the player.
            host.modalPresentationStyle = .fullScreen
            host.overrideUserInterfaceStyle = .dark
        } else {
            host.sheetPresentationController?.prefersGrabberVisible = true
            host.sheetPresentationController?.detents = [.large()]
        }
        present(host, animated: true)
    }

    private func presentFilter(for game: Game) {
        let isWhatSong = game == .whatSong
        let isWhoSings = game == .whoSings
        guard let songs = isWhatSong ? playableSongs : isWhoSings ? counts.lyrical : syncedSongs else { return }
        let host = UIHostingController(rootView: GameSetupView(
            title: game.title,
            songs: songs,
            minimum: isWhatSong ? 2 : 1,
            showsWhatSongOptions: isWhatSong,
            whoSings: isWhoSings,
            onCancel: { [weak self] in self?.dismiss(animated: true) },
            onStart: { [weak self] selected in
                guard let self else { return }
                if isWhoSings {
                    self.onLaunch(.whoSings(selected, difficulty: WhoSingsSettings.savedDifficulty()))
                } else if isWhatSong {
                    self.onLaunch(.whatSong(selected, snippetDuration: WhatSongSettings.savedSnippetDuration(), difficulty: WhatSongSettings.savedDifficulty()))
                } else {
                    self.onLaunch(.guessLyrics(selected))
                }
            }
        ))
        host.sheetPresentationController?.prefersGrabberVisible = true
        present(host, animated: true)
    }
}

/// The games, as Liquid Glass cards.
private struct GamesBoard: View {
    let songCount: Int
    @ObservedObject var counts: LibraryGamesViewController.Counts
    let onPlay: (LibraryGamesViewController.Game) -> Void
    let onFilter: (LibraryGamesViewController.Game) -> Void
    let onPlayground: (PlaygroundMode) -> Void
    @ObservedObject private var model = SingAlongModel.shared
    /// Asked to download the vocal model before opening it.
    @State private var asksModelFor: PlaygroundMode?
    /// Opens once the model it's downloading is in.
    @State private var opensAfterDownload: PlaygroundMode?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16)], spacing: 16) {
                ForEach(LibraryGamesViewController.Game.allCases) { game in
                    card(game)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            VStack(alignment: .leading, spacing: 4) {
                Text("Lab")
                    .font(.title2.bold())
                Text("Silly things to do with your songs.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 20)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16)], spacing: 16) {
                ForEach(PlaygroundMode.allCases) { mode in
                    playgroundCard(mode)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, streamedOnly > 0 ? 8 : 24)

            if streamedOnly > 0 {
                Text("Music Tiles and the Lab read the whole song: download your server songs to play them there.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)
            }
        }
        .alert("Download the Vocal Model?", isPresented: Binding(get: { asksModelFor != nil }, set: { if !$0 { asksModelFor = nil } }), presenting: asksModelFor) { mode in
            Button("Download (\(SingAlongModel.downloadSize))") {
                opensAfterDownload = mode
                withAnimation(.smooth) { model.download() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It separates the vocals from the music, on this device. You can delete it at any time in Settings › Extras › Vocal Separation.")
        }
        .onChange(of: model.state) { _, state in
            guard let mode = opensAfterDownload else { return }
            switch state {
            case .installed:
                opensAfterDownload = nil
                onPlayground(mode)
            case .notInstalled, .failed:
                opensAfterDownload = nil
            default:
                break
            }
        }
    }

    /// Needs the separation model, not downloaded yet.
    private func needsModel(_ mode: PlaygroundMode) -> Bool {
        mode != .echoes && !model.isInstalled
    }

    /// The orange line under a card that needs the model.
    private func modelLine(_ mode: PlaygroundMode) -> String? {
        guard needsModel(mode), SingAlongModel.isSupported else { return nil }
        switch model.state {
        case .downloading(let fraction):
            return String(localized: "Downloading the vocal model… \(fraction.formatted(.percent.precision(.fractionLength(0))))")
        case .installing:
            return String(localized: "Installing the vocal model…")
        default:
            return String(localized: "Requires the vocal model")
        }
    }

    private func open(_ mode: PlaygroundMode) {
        guard needsModel(mode) else { return onPlayground(mode) }
        switch model.state {
        case .downloading, .installing: opensAfterDownload = mode
        default: asksModelFor = mode
        }
    }

    /// Server songs heard over the network only.
    private var streamedOnly: Int {
        guard let playable = counts.playable, let decodable = counts.decodable else { return 0 }
        return playable.count - decodable.count
    }

    private func playgroundDetail(_ mode: PlaygroundMode) -> String? {
        switch mode {
        case .aCappella, .remix:
            return SingAlongModel.isSupported || model.isInstalled ? nil : HiddenSettings.needsModelNote
        case .echoes:
            return counts.lyrical.map { $0.count < 2 ? String(localized: "Needs the lyrics of two songs") : nil } ?? nil
        case .mashup:
            guard SingAlongModel.isSupported || model.isInstalled else { return HiddenSettings.needsModelNote }
            return counts.decodable.map { $0.count < 2 ? String(localized: "Needs two songs") : nil } ?? nil
        }
    }

    private func isAvailable(_ mode: PlaygroundMode) -> Bool {
        if mode == .echoes { return (counts.lyrical?.count ?? 0) >= 2 }
        guard counts.decodable?.isEmpty == false else { return false }
        switch mode {
        case .aCappella, .remix: return model.isInstalled || SingAlongModel.isSupported
        case .echoes: return false
        case .mashup: return (model.isInstalled || SingAlongModel.isSupported) && (counts.decodable?.count ?? 0) >= 2
        }
    }

    private func playgroundCard(_ mode: PlaygroundMode) -> some View {
        let available = isAvailable(mode)
        return HStack(spacing: 14) {
            Image(systemName: mode.systemImage)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .glassEffect(.regular.tint(mode.color), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(mode.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(playgroundDetail(mode) ?? mode.tagline)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if available, let line = modelLine(mode) {
                    Text(line)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.numericText())
                        .transition(.blurReplace)
                }
            }
            Spacer(minLength: 4)
            Button {
                open(mode)
            } label: {
                Image(systemName: "chevron.right")
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(mode.color)
            .disabled(!available)
            .accessibilityLabel("Open")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .opacity(available ? 1 : 0.55)
        .contentShape(.rect(cornerRadius: 24))
        .onTapGesture { if available { open(mode) } }
    }

    private func isAvailable(_ game: LibraryGamesViewController.Game) -> Bool {
        switch game {
        case .coversSnake: songCount > 0
        case .guessLyrics: counts.synced?.isEmpty == false
        case .whatSong: (counts.playable?.count ?? 0) >= 2
        case .whoSings: counts.lyricalArtists >= WhoSingsSettings.minimumArtists
        case .musicTiles: counts.decodable?.isEmpty == false
        }
    }

    private func detail(_ game: LibraryGamesViewController.Game) -> String? {
        switch game {
        case .coversSnake: String(localized: "\(songCount) playable songs")
        case .guessLyrics: counts.synced.map { String(localized: "\($0.count) songs with synced lyrics") }
        case .whatSong: counts.playable.map { String(localized: "\($0.count) playable songs") }
        case .musicTiles: counts.decodable.map { String(localized: "\($0.count) playable songs") }
        case .whoSings: counts.lyrical.map { _ in
            counts.lyricalArtists >= WhoSingsSettings.minimumArtists
                ? String(localized: "\(counts.lyricalArtists) artists with lyrics")
                : String(localized: "Needs lyrics from \(WhoSingsSettings.minimumArtists) artists")
        }
        }
    }

    private func card(_ game: LibraryGamesViewController.Game) -> some View {
        let available = isAvailable(game)
        return HStack(spacing: 14) {
            Group {
                if game == .coversSnake {
                    SnakeGlyph()
                } else {
                    Image(systemName: game.systemImage)
                        .font(.system(size: 20, weight: .semibold))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .glassEffect(.regular.tint(game.color), in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text(game.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(detail(game) ?? game.tagline)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 4)
            if game.hasFilter, available {
                Button {
                    onFilter(game)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                // The game's own color, like its play button.
                .tint(game.color)
                .accessibilityLabel("Choose Songs")
            }
            Button {
                onPlay(game)
            } label: {
                Image(systemName: "play.fill")
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(game.color)
            .disabled(!available)
            .accessibilityLabel("Play")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .opacity(available || detail(game) == nil ? 1 : 0.55)
        .contentShape(.rect(cornerRadius: 24))
        .onTapGesture { if available { onPlay(game) } }
    }
}

/// Covers Snake's icon: chunky cubes and a triangle head, like in the game.
private struct SnakeGlyph: View {
    var body: some View {
        Canvas { context, size in
            let c = size.width / 4
            let gap: CGFloat = 2
            // Tail rising into a row of cubes, then the head.
            for (x, y) in [(0, 0), (0, 1), (1, 1), (2, 1)] {
                let rect = CGRect(x: CGFloat(x) * c + gap / 2, y: CGFloat(y) * c + gap / 2, width: c - gap, height: c - gap)
                context.fill(Path(roundedRect: rect, cornerRadius: c * 0.22), with: .foreground)
            }
            var head = Path()
            head.move(to: CGPoint(x: 3 * c + gap / 2, y: c))
            head.addLine(to: CGPoint(x: 4 * c, y: 1.5 * c))
            head.addLine(to: CGPoint(x: 3 * c + gap / 2, y: 2 * c))
            head.closeSubpath()
            context.fill(head, with: .foreground)
        }
        .frame(width: 30, height: 15)
        .accessibilityHidden(true)
    }
}

// MARK: - Game Setup

/// What Song Is That?'s saved choices.
enum WhatSongSettings {
    static let durationKey = "whatSongDuration"
    static let difficultyKey = "whatSongDifficulty"
    static let durations: [TimeInterval] = [10, 15, 30]

    static func savedSnippetDuration() -> TimeInterval {
        let saved = UserDefaults.standard.double(forKey: durationKey)
        return durations.contains(saved) ? saved : 15
    }

    static func savedDifficulty() -> WhatSongDifficulty {
        UserDefaults.standard.string(forKey: difficultyKey).flatMap(WhatSongDifficulty.init(rawValue:)) ?? .medium
    }
}

/// Before What Comes Next? or What Song Is That?: the game's options, then
/// the artists or albums it draws from, picked like covers in a grid.
struct GameSetupView: View {
    enum Grouping: CaseIterable {
        case artists, albums
        var title: String { self == .artists ? String(localized: "Artists") : String(localized: "Albums") }
    }

    private struct Source: Identifiable {
        let name: String
        let songs: [Song]
        /// Who Sings This?: the artists of its songs, counted once.
        var artists: Set<String> = []
        var id: String { name }
    }

    let title: String
    let songs: [Song]
    /// Fewest songs a game needs.
    let minimum: Int
    /// What Song Is That? shows its snippet and difficulty pickers.
    let showsWhatSongOptions: Bool
    /// Who Sings This?: its own difficulty, and enough artists.
    var whoSings = false
    let onCancel: () -> Void
    let onStart: ([Song]) -> Void

    @AppStorage(WhatSongSettings.durationKey) private var duration: Double = 15
    @AppStorage(WhatSongSettings.difficultyKey) private var difficultyRaw = WhatSongDifficulty.medium.rawValue
    @AppStorage(WhoSingsSettings.difficultyKey) private var whoSingsDifficultyRaw = WhatSongDifficulty.medium.rawValue
    @State private var grouping = Grouping.artists
    /// Left out rather than picked: everything starts selected. Each
    /// grouping keeps its own, so switching never loses a choice.
    @State private var excludedByGrouping: [Grouping: Set<String>] = [:]
    /// Grouped once: regrouping on every switch made it late.
    private let sources: [Grouping: [Source]]

    init(title: String, songs: [Song], minimum: Int, showsWhatSongOptions: Bool, whoSings: Bool = false, onCancel: @escaping () -> Void, onStart: @escaping ([Song]) -> Void) {
        self.title = title
        self.songs = songs
        self.minimum = minimum
        self.showsWhatSongOptions = showsWhatSongOptions
        self.whoSings = whoSings
        self.onCancel = onCancel
        self.onStart = onStart
        func source(_ group: (key: String, value: [Song])) -> Source {
            Source(name: group.key, songs: group.value, artists: whoSings ? Set(group.value.map(LibraryIndex.artistName(for:))) : [])
        }
        let artists = Dictionary(grouping: songs) { ArtistMerges.main(for: $0.albumArtist ?? $0.artist) }
            .map(source)
            // Most songs first: the artists the game will mostly be about.
            .sorted { ($0.songs.count, $1.name.lowercased()) > ($1.songs.count, $0.name.lowercased()) }
        let albums = Dictionary(grouping: songs, by: \.album)
            .map(source)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sources = [.artists: artists, .albums: albums]
    }

    private var excluded: Set<String> { excludedByGrouping[grouping] ?? [] }

    /// The groups left in, rather than every song looked at again on each
    /// tap (that made the panel stutter).
    private var selectedSources: [Source] {
        let excluded = excluded
        return (sources[grouping] ?? []).filter { !excluded.contains($0.name) }
    }

    /// In the library's order, as before.
    private var selectedSongs: [Song] {
        let ids = Set(selectedSources.flatMap { $0.songs.map(\.id) })
        return songs.filter { ids.contains($0.id) }
    }

    var body: some View {
        let selected = selectedSources
        let count = selected.reduce(0) { $0 + $1.songs.count }
        let enough = whoSings
            ? selected.reduce(into: Set<String>()) { $0.formUnion($1.artists) }.count >= WhoSingsSettings.minimumArtists
            : count >= minimum
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if showsWhatSongOptions {
                        option("Snippet") {
                            GlassSegmentedPicker(
                                String(localized: "Snippet"),
                                options: WhatSongSettings.durations,
                                selection: Binding(get: { WhatSongSettings.durations.contains(duration) ? duration : 15 }, set: { duration = $0 }),
                                title: { String(localized: "\(Int($0)) s") },
                                commitsWhenSettled: true
                            )
                        }
                        option("Difficulty") {
                            GlassSegmentedPicker(
                                String(localized: "Difficulty"),
                                options: WhatSongDifficulty.allCases,
                                selection: Binding(get: { WhatSongDifficulty(rawValue: difficultyRaw) ?? .medium }, set: { difficultyRaw = $0.rawValue }),
                                title: \.title,
                                commitsWhenSettled: true
                            )
                        }
                    }
                    if whoSings {
                        option("Difficulty") {
                            GlassSegmentedPicker(
                                String(localized: "Difficulty"),
                                options: WhatSongDifficulty.allCases,
                                selection: Binding(get: { WhatSongDifficulty(rawValue: whoSingsDifficultyRaw) ?? .medium }, set: { whoSingsDifficultyRaw = $0.rawValue }),
                                title: \.title,
                                commitsWhenSettled: true
                            )
                        }
                        Text(whoSingsHint)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, -12)
                    }
                    option("Songs From") {
                        GlassSegmentedPicker(String(localized: "Songs From"), options: Grouping.allCases, selection: Binding(get: { grouping }, set: { new in
                            withAnimation(StatsMotion.page) { grouping = new }
                        }), title: \.title)
                    }
                    pages
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    onStart(selectedSongs)
                } label: {
                    Text(enough ? String(localized: "Play \(count) Songs") : whoSings ? String(localized: "Choose \(WhoSingsSettings.minimumArtists)+ Artists") : String(localized: "Choose More Songs"))
                        .font(.headline)
                        .contentTransition(.numericText())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .disabled(!enough)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .animation(.smooth, value: count)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { onCancel() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(excluded.isEmpty ? "None" : "All") {
                        withAnimation(.smooth) {
                            excludedByGrouping[grouping] = excluded.isEmpty ? Set((sources[grouping] ?? []).map(\.name)) : []
                        }
                    }
                }
            }
        }
        .tint(AppTint.gamesColor)
    }

    private var whoSingsHint: String {
        switch WhatSongDifficulty(rawValue: whoSingsDifficultyRaw) ?? .medium {
        case .easy: String(localized: "Two lines, four artists.")
        case .medium: String(localized: "One line, four artists.")
        case .hard: String(localized: "One line, six artists, often of the same genre.")
        }
    }

    /// The pages slide and fade, like Stats'. Only the one shown is there,
    /// built as it scrolls: both laid out in full (every avatar and cover)
    /// made the panel late.
    private var pages: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Grouping.allCases, id: \.self) { page in
                if page == grouping {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 14)], spacing: 18) {
                        ForEach(sources[page] ?? []) { source in
                            cell(source, in: page)
                        }
                    }
                    // Artists to the left of Albums.
                    .transition(.offset(x: page == .artists ? -56 : 56).combined(with: .opacity))
                }
            }
        }
    }

    private func option<Content: View>(_ label: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func cell(_ group: Source, in page: Grouping) -> some View {
        let isOn = !(excludedByGrouping[page] ?? []).contains(group.name)
        return Button {
            withAnimation(.snappy) {
                if isOn { excludedByGrouping[page, default: []].insert(group.name) } else { excludedByGrouping[page]?.remove(group.name) }
            }
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    Group {
                        if page == .artists {
                            GeometryReader { proxy in
                                ArtistAvatarView(artistName: group.name, songs: group.songs, size: proxy.size.width)
                            }
                        } else {
                            TileArtwork(source: group.songs.first?.artworkSource, cornerRadius: 12, points: 120)
                        }
                    }
                    .aspectRatio(1, contentMode: .fit)
                    .saturation(isOn ? 1 : 0)
                    .opacity(isOn ? 1 : 0.4)
                    if isOn {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .glassEffect(.regular.tint(AppTint.gamesColor), in: .circle)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                VStack(spacing: 1) {
                    Text(group.name)
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                    Text("\(group.songs.count) songs")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .opacity(isOn ? 1 : 0.5)
            }
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: isOn)
    }
}

// MARK: - Pause

/// The games' pause screen, like Music Tiles': go on, or stop here and see
/// the score so far.
struct GamePauseOverlay: View {
    let onResume: () -> Void
    let onEnd: () -> Void

    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
            VStack(spacing: 14) {
                Text("Paused")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.bottom, 12)
                Button(action: onResume) {
                    Label("Resume", systemImage: "play.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                }
                .buttonStyle(.glassProminent)
                Button(action: onEnd) {
                    Text("End Game")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                }
                .buttonStyle(.glass)
            }
            .padding(.horizontal, 40)
        }
        .transition(.opacity)
    }
}

/// The pause button at the top left of a game.
struct GamePauseButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "pause.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(true), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Pause")
    }
}

// MARK: - Playground

enum PlaygroundMode: CaseIterable, Identifiable {
    case aCappella, remix, mashup, echoes

    var id: Self { self }

    var title: String {
        switch self {
        case .aCappella: String(localized: "A Cappella")
        case .echoes: String(localized: "Echoes")
        case .mashup: String(localized: "Mashup")
        case .remix: String(localized: "Remix")
        }
    }

    var tagline: String {
        switch self {
        case .aCappella: String(localized: "Just the vocals, no music.")
        case .echoes: String(localized: "The lines your songs have in common.")
        case .mashup: String(localized: "The vocals of one song over the music of another.")
        case .remix: String(localized: "Any song remade as house, phonk or lo-fi.")
        }
    }

    var systemImage: String {
        switch self {
        case .aCappella: "music.mic"
        case .echoes: EchoesView.symbol
        case .mashup: "waveform.and.mic"
        case .remix: "slider.vertical.3"
        }
    }

    var color: Color {
        switch self {
        case .aCappella: AppTint.red.color
        case .echoes: AppTint.green.color
        case .mashup: AppTint.purple.color
        case .remix: AppTint.blue.color
        }
    }
}

/// Picks the song to play with (A Cappella), or opens a playground.
struct PlaygroundView: View {
    let mode: PlaygroundMode
    let songs: [Song]
    let onClose: () -> Void

    static let aCappellaRecentKey = "aCappellaRecent"
    @State private var playing: Song?

    var body: some View {
        switch mode {
        case .aCappella:
            // The same picker as Music Tiles; the song plays full screen over it.
            MusicTilesPickerView(songs: songs, title: mode.title, showsDifficulty: false, recentKey: Self.aCappellaRecentKey, onCancel: onClose) { song, _ in
                let ids = [song.id] + MusicTilesGame.recentIDs(from: UserDefaults.standard.string(forKey: Self.aCappellaRecentKey) ?? "").filter { $0 != song.id }
                UserDefaults.standard.set(ids.prefix(6).map(\.uuidString).joined(separator: "\n"), forKey: Self.aCappellaRecentKey)
                playing = song
            }
            .fullScreenCover(item: $playing) { song in
                ACappellaView(song: song) { playing = nil }
            }
        case .mashup:
            MashupView(songs: songs, onClose: onClose)
        case .remix:
            RemixView(songs: songs, onClose: onClose)
        case .echoes:
            NavigationStack {
                EchoesView(songs: songs)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(role: .close) { onClose() }
                        }
                    }
            }
        }
    }
}

/// One song, decoded for the Playground, its vocals separated on request.
@MainActor
final class PlaygroundSong: ObservableObject {
    @Published private(set) var track: StageTrack?
    @Published private(set) var failed = false
    /// How far the separation is, while it runs.
    @Published private(set) var separation: Double?
    @Published private(set) var vocalsReady = false
    @Published private(set) var time: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var isPlaying = false
    /// Looking for where the singing starts, to play from there.
    @Published private(set) var findsVoice = false

    let song: Song
    private var stage: PlaygroundStage?
    private var onsetJob: Task<Void, Never>?
    private var loadJob: Task<Void, Never>?
    private var separationTask: Task<Bool, Never>?
    private var timer: Timer?
    private var wantsSeparation = false
    private var resumesPlayer = false

    init(song: Song) {
        self.song = song
    }

    func load(separating: Bool) {
        wantsSeparation = wantsSeparation || separating
        guard track == nil else {
            if separating { separate() }
            return
        }
        guard loadJob == nil else { return }
        let url = song.isMediaLibraryItem ? song.fileURL : song.playableFileURL
        loadJob = Task {
            let track = await Task.detached(priority: .userInitiated) { await StageTrack.load(url) }.value
            loadJob = nil
            guard let track, !Task.isCancelled else {
                failed = !Task.isCancelled
                return
            }
            self.track = track
            duration = Double(track.count) / StageTrack.sampleRate
            if wantsSeparation { separate() }
        }
    }

    func separate() {
        wantsSeparation = true
        guard let track, !vocalsReady, separationTask == nil else { return }
        separation = 0
        let id = song.id
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in
                if self?.separation != nil { self?.separation = fraction }
            }
        }
        let task = Task.detached(priority: .userInitiated) {
            await VocalSeparator.separateAll(track, id: id, progress: report)
        }
        separationTask = task
        Task {
            let done = await task.value
            guard separationTask == task else { return }
            separationTask = nil
            separation = nil
            vocalsReady = done
            if !done { failed = true }
        }
    }

    /// Plays the vocals from where the singing starts, once the separation
    /// gets there: no silent intro.
    func playFromVoice() {
        guard onsetJob == nil else { return }
        findsVoice = true
        onsetJob = Task {
            defer {
                onsetJob = nil
                findsVoice = false
            }
            while track == nil, !failed {
                try? await Task.sleep(for: .milliseconds(150))
                if Task.isCancelled { return }
            }
            guard let track else { return }
            var scanned = 0
            var onset: Int?
            while scanned < track.count, onset == nil, !Task.isCancelled {
                guard track.isReady(sample: scanned) else {
                    if failed || (separationTask == nil && !vocalsReady) { break }
                    try? await Task.sleep(for: .milliseconds(150))
                    continue
                }
                let from = scanned
                let to = min(track.count, (scanned / VocalSeparator.stride + 1) * VocalSeparator.stride)
                onset = await Task.detached(priority: .userInitiated) { Self.voiceOnset(in: track, from: from, to: to) }.value
                scanned = to
            }
            // Started by hand meanwhile: left alone.
            guard !Task.isCancelled, stage == nil else { return }
            stage = PlaygroundStage(vocalsOf: track)
            let start = max(0, Double(onset ?? 0) / StageTrack.sampleRate - 0.4)
            seek(to: start)
            self.start()
        }
    }

    /// The first moment the vocals are clearly heard: a few windows in a row
    /// louder than what bleeds from the music.
    nonisolated private static func voiceOnset(in track: StageTrack, from: Int, to: Int) -> Int? {
        let window = 2048
        var loud = 0
        var start = from
        while start + window <= to {
            var energy: Float = 0
            for i in start..<(start + window) {
                let mono = (track.vocalsLeft[i] + track.vocalsRight[i]) / 2
                energy += mono * mono
            }
            if (energy / Float(window)).squareRoot() > 0.03 {
                loud += 1
                if loud == 3 { return start - 2 * window }
            } else {
                loud = 0
            }
            start += window
        }
        return nil
    }

    /// The vocals alone, played as they're separated.
    func toggleVocals() {
        if isPlaying {
            stage?.pause()
            update()
            return
        }
        guard let track else { return }
        if stage == nil { stage = PlaygroundStage(vocalsOf: track) }
        start()
    }

    func play(left: [Float], right: [Float]) {
        stage?.stop()
        stage = PlaygroundStage(left: left, right: right)
        start()
    }

    func seek(to time: TimeInterval) {
        stage?.seek(to: time)
        self.time = time
    }

    /// Leaving: everything stops, and the music comes back if it was playing.
    func close() {
        stage?.stop()
        stage = nil
        timer?.invalidate()
        timer = nil
        onsetJob?.cancel()
        loadJob?.cancel()
        separationTask?.cancel()
        separationTask = nil
        separation = nil
        isPlaying = false
        if resumesPlayer {
            resumesPlayer = false
            AppModel.shared.playerVM.togglePlayPause()
        }
    }

    private func start() {
        let player = AppModel.shared.playerVM
        if player.isPlaying {
            resumesPlayer = true
            player.togglePlayPause()
        }
        try? AVAudioSession.sharedInstance().setActive(true)
        stage?.play()
        update()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func update() {
        guard let stage else { return }
        if stage.durationTime != duration, track == nil || stage.isRendered { duration = stage.durationTime }
        time = stage.time
        if isPlaying != stage.isPlaying { isPlaying = stage.isPlaying }
        if !stage.isPlaying {
            stage.pause()
            timer?.invalidate()
            timer = nil
        }
    }
}

/// Plays samples from memory; on vocals still being separated, it waits
/// where they aren't ready yet.
final class PlaygroundStage: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode?
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let count: Int
    /// Keeps the vocals alive, and says which are ready.
    private let track: StageTrack?
    let isRendered: Bool

    private let playing = Atomic<Bool>(false)
    private let seekTarget = Atomic<Int>(-1)
    private let position = Atomic<Int>(0)
    // Audio thread only.
    private var cursor = 0

    init(vocalsOf track: StageTrack) {
        left = track.vocalsLeft
        right = track.vocalsRight
        count = track.count
        self.track = track
        isRendered = false
    }

    init(left samplesLeft: [Float], right samplesRight: [Float]) {
        count = min(samplesLeft.count, samplesRight.count)
        left = .allocate(capacity: max(1, count))
        right = .allocate(capacity: max(1, count))
        left.initialize(from: samplesLeft, count: count)
        right.initialize(from: samplesRight, count: count)
        track = nil
        isRendered = true
    }

    deinit {
        stop()
        if isRendered {
            left.deallocate()
            right.deallocate()
        }
    }

    var time: TimeInterval { Double(position.load(ordering: .relaxed)) / StageTrack.sampleRate }
    var durationTime: TimeInterval { Double(count) / StageTrack.sampleRate }
    var isPlaying: Bool { playing.load(ordering: .relaxed) }

    func play() {
        if position.load(ordering: .relaxed) >= count { seek(to: 0) }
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
            engine.prepare()
        }
        if !engine.isRunning { try? engine.start() }
    }

    func pause() {
        playing.store(false, ordering: .relaxed)
        if engine.isRunning { engine.pause() }
    }

    func seek(to time: TimeInterval) {
        let sample = min(count, max(0, Int(time * StageTrack.sampleRate)))
        seekTarget.store(sample, ordering: .relaxed)
        position.store(sample, ordering: .relaxed)
    }

    func stop() {
        playing.store(false, ordering: .relaxed)
        engine.stop()
        if let node { engine.detach(node) }
        node = nil
    }

    private func render(_ frames: Int, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>) {
        outL.update(repeating: 0, count: frames)
        outR.update(repeating: 0, count: frames)
        let seek = seekTarget.exchange(-1, ordering: .relaxed)
        if seek >= 0 { cursor = seek }
        guard playing.load(ordering: .relaxed) else { return }
        for i in 0..<frames {
            if cursor >= count {
                playing.store(false, ordering: .relaxed)
                break
            }
            // Not separated yet: waits there.
            if let track, !track.isReady(sample: cursor) { break }
            outL[i] = left[cursor]
            outR[i] = right[cursor]
            cursor += 1
        }
        position.store(cursor, ordering: .relaxed)
    }
}

private func playgroundClock(_ time: TimeInterval) -> String {
    let seconds = max(0, Int(time))
    return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
}

/// The song's vocals alone.
private struct ACappellaView: View {
    @StateObject private var model: PlaygroundSong
    let onClose: () -> Void

    init(song: Song, onClose: @escaping () -> Void) {
        _model = StateObject(wrappedValue: PlaygroundSong(song: song))
        self.onClose = onClose
    }

    private var status: String? {
        if model.failed { return String(localized: "This song couldn't be prepared.") }
        if model.track == nil { return String(localized: "Preparing the song…") }
        if model.findsVoice { return String(localized: "Finding where the singing starts…") }
        if let progress = model.separation { return String(localized: "Taking out the music… \(Int(progress * 100))%") }
        return nil
    }

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width - 64, proxy.size.height * 0.42)
            VStack(spacing: 0) {
                HStack {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 44, height: 44)
                            .glassEffect(.regular.interactive(true), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                    Spacer()
                    Text("A Cappella")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                .padding(.horizontal, 20)

                Spacer(minLength: 16)
                ArtworkImage(source: model.song.artworkSource, points: 360)
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .shadow(color: .black.opacity(0.3), radius: 24, y: 10)
                    .scaleEffect(model.isPlaying ? 1 : 0.86)
                    .animation(.spring(response: 0.5, dampingFraction: 0.72), value: model.isPlaying)
                Spacer(minLength: 16)

                VStack(alignment: .leading, spacing: 2) {
                    Text(model.song.title.titleDisplay)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(model.song.artist.artistDisplay)
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)

                VStack(spacing: 6) {
                    LiquidGlassSeekSlider(value: model.time, duration: model.duration) { model.seek(to: $0) }
                        .frame(height: 24)
                    HStack {
                        Text(playgroundClock(model.time))
                        Spacer()
                        Text(status ?? "")
                            .lineLimit(1)
                            .contentTransition(.numericText())
                        Spacer()
                        Text("-" + playgroundClock(model.duration - model.time))
                    }
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .disabled(model.track == nil)

                HStack {
                    Button { model.toggleVocals() } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 76, height: 76)
                            .glassEffect(.regular.interactive(true), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .opacity(model.findsVoice ? 0.4 : 1)
                }
                .disabled(model.track == nil || model.findsVoice)
                .padding(.top, 28)
                Spacer(minLength: 40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            PlayerBackgroundRepresentable(artwork: model.song.artworkSource, showsMotion: false)
                .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .animation(.smooth, value: status)
        .onAppear {
            model.load(separating: true)
            model.playFromVoice()
        }
        .onDisappear { model.close() }
    }
}
