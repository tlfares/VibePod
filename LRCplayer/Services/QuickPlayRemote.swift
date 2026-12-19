import Combine
import Foundation
import UIKit
import WidgetKit

/// The Quick Play widget's albums and playlists. It keeps the widget's
/// snapshot in step with Home's suggestions, the Pinned shelf, the playlists
/// and what plays, and plays what the widget is tapped on.
@MainActor
final class QuickPlayRemote {
    static let shared = QuickPlayRemote()

    /// Sharp on the large widget's cards (about 80 points).
    nonisolated private static let artworkPixels: CGFloat = 240
    private static let itemLimit = 10

    private var cancellables = Set<AnyCancellable>()
    /// Covers and the snapshot are written here, in order.
    private let queue = DispatchQueue(label: "com.fares.lrc.player.quickplay", qos: .utility)

    private init() {}

    func start() {
        guard cancellables.isEmpty, QuickPlayStore.directoryURL != nil else { return }
        let library = AppModel.shared.libraryVM, player = MusicPlayerService.shared
        let changes: [AnyPublisher<Void, Never>] = [
            library.$index.map { _ in () }.eraseToAnyPublisher(),
            library.$playlists.map { _ in () }.eraseToAnyPublisher(),
            library.$pinnedAlbums.map { _ in () }.eraseToAnyPublisher(),
            library.$pinnedPlaylists.map { _ in () }.eraseToAnyPublisher(),
            RecentPlayedStore.shared.$entries.map { _ in () }.eraseToAnyPublisher(),
            player.$queue.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.writeSnapshot() }
            .store(in: &cancellables)
        // Home's suggestion settings changed since: caught on the way out.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.writeSnapshot() }
            .store(in: &cancellables)
    }

    // MARK: Snapshot

    /// Writes the widget's albums and playlists, their covers first; the
    /// widget reloads only if something changed.
    func writeSnapshot() {
        let library = AppModel.shared.libraryVM
        var covers: [String: ArtworkSource] = [:]
        func items(_ homeItems: [HomeItem]) -> [QuickPlayItem] {
            homeItems.map { home in
                let (item, source) = Self.item(home, library: library)
                if let name = item.artwork, let source { covers[name] = source }
                return item
            }
        }

        let defaults = UserDefaults.standard
        var albums = defaults.object(forKey: HomeSuggestions.albumsKey) as? Bool ?? true
        var playlists = defaults.object(forKey: HomeSuggestions.playlistsKey) as? Bool ?? true
        // Home suggesting only artists: the widget can't play those.
        if !albums && !playlists { albums = true; playlists = true }
        let suggested = HomeSuggestions.pick(
            libraryVM: library,
            recent: HomeShelfData.recentlyPlayed(library, store: .shared).map(\.item),
            options: .init(rows: Self.itemLimit / 2, playlists: playlists, albums: albums, artists: false,
                           hidden: HomeSuggestions.hiddenIDs(defaults.string(forKey: HomeSuggestions.hiddenKey) ?? ""))
        ).compactMap { suggestion -> HomeItem? in
            if case let .item(item) = suggestion { return item }
            return nil
        }

        let snapshot = QuickPlaySnapshot(
            suggestions: items(Array(suggested.prefix(Self.itemLimit))),
            pinned: items(Array(HomeShelfData.pinned(library).prefix(Self.itemLimit))),
            playlists: items(library.playlists
                .filter { !$0.songs.isEmpty }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map(HomeItem.playlist)),
            recent: items(Array(HomeShelfData.recentlyPlayed(library, store: .shared).map(\.item).filter { item in
                if case let .playlist(playlist) = item { return !playlist.songs.isEmpty }
                return true
            }.prefix(Self.itemLimit))),
            added: items(Array(HomeShelfData.recentlyAdded(library).prefix(Self.itemLimit))),
            playingID: playingID()
        )

        queue.async {
            Self.writeCovers(covers)
            if QuickPlayStore.write(snapshot) {
                DispatchQueue.main.async {
                    WidgetCenter.shared.reloadTimelines(ofKind: WidgetKind.quickPlay)
                }
            }
        }
    }

    /// Returns once the snapshot asked for so far is on disk.
    func snapshotWritten() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    private static func item(_ home: HomeItem, library: LibraryViewModel) -> (QuickPlayItem, ArtworkSource?) {
        switch home {
        case let .album(album):
            let source = album.artworkSource
            return (QuickPlayItem(id: id(of: album), kind: .album, title: album.title,
                                  subtitle: album.artist.artistDisplay, artwork: source.map(fileName)), source)
        case let .playlist(playlist):
            let source = library.playlistArtwork(playlist)
            return (QuickPlayItem(id: id(of: playlist), kind: .playlist, title: playlist.name,
                                  subtitle: playlist.isAutolist ? String(localized: "Autolist") : String(localized: "Playlist"),
                                  artwork: source.map(fileName)), source)
        }
    }

    private static func id(of album: Album) -> String {
        "album:\(album.id.pinKey)|\(album.id.singleSongID?.uuidString ?? "")"
    }

    private static func id(of playlist: Playlist) -> String {
        "playlist:\(playlist.id.uuidString)"
    }

    /// Named after what's drawn on it: a cover changed gets a new file.
    private static func fileName(_ source: ArtworkSource) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in source.cacheKey.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16) + ".jpg"
    }

    /// Draws the covers the widget lacks, and drops those it no longer shows.
    nonisolated private static func writeCovers(_ covers: [String: ArtworkSource]) {
        guard let directory = QuickPlayStore.directoryURL else { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, source) in covers {
            let url = directory.appendingPathComponent(name)
            guard !manager.fileExists(atPath: url.path),
                  let image = ArtworkImageCache.shared.imageSync(for: source, points: artworkPixels / 3),
                  let data = resized(image).jpegData(compressionQuality: 0.82) else { continue }
            try? data.write(to: url, options: .atomic)
        }
        let files = (try? manager.contentsOfDirectory(atPath: directory.path)) ?? []
        for file in files where file.hasSuffix(".jpg") && covers[file] == nil {
            try? manager.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    nonisolated private static func resized(_ image: UIImage) -> UIImage {
        let side = artworkPixels
        guard image.size.width * image.scale > side else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    // MARK: Playing

    /// The album or playlist the queue holds, in any order.
    private func playingID() -> String? {
        let player = MusicPlayerService.shared, library = AppModel.shared.libraryVM
        guard let song = player.currentSong, !player.queue.isEmpty else { return nil }
        if !song.album.isEmpty, player.queue.allSatisfy({ $0.album == song.album }),
           let album = library.album(containing: song) {
            return Self.id(of: album)
        }
        let queued = Set(player.queue.map(\.id))
        return library.playlists
            .first { !$0.songs.isEmpty && $0.songs.count == queued.count && Set($0.songs) == queued }
            .map(Self.id(of:))
    }

    /// Plays it as its page's Play button would, or carries on with it if
    /// it's the one playing; the widget then shows the player.
    func play(_ id: String) {
        let model = AppModel.shared, player = MusicPlayerService.shared
        if id == playingID() {
            if !player.isPlaying { player.play() }
        } else if let item = resolve(id) {
            let shuffled = model.playerVM.shuffleMode == .on
            switch item {
            case let .album(album): model.playerVM.play(album.songs, shuffled: shuffled)
            case let .playlist(playlist): model.playerVM.playPlaylist(playlist, shuffled: shuffled)
            }
        } else {
            return
        }
        QuickPlayMode.showsPlayer = true
        writeSnapshot()
    }

    private func resolve(_ id: String) -> HomeItem? {
        let library = AppModel.shared.libraryVM
        if id.hasPrefix("playlist:") {
            return UUID(uuidString: String(id.dropFirst("playlist:".count)))
                .flatMap(library.playlist(withID:))
                .flatMap { $0.songs.isEmpty ? nil : HomeItem.playlist($0) }
        }
        return library.albums.first { Self.id(of: $0) == id }.map(HomeItem.album)
    }
}

// MARK: - Intents, app side

extension PlayQuickPlayItemIntent {
    func runPlay() async {
        let id = itemID
        await MainActor.run { QuickPlayRemote.shared.play(id) }
        await MusicPlayerService.shared.widgetStateWritten()
        await QuickPlayRemote.shared.snapshotWritten()
    }
}
