import Combine
import SwiftUI

/// Offers to find a cover when a song without one plays: found for sure
/// on Spotify, it's set at once (and can be undone); in doubt, the cover
/// picker opens on the artist's releases.
@MainActor
final class MissingCoverPrompt: ObservableObject {
    static let shared = MissingCoverPrompt()

    enum Phase: Equatable {
        case offer
        case searching
        case found(UIImage)
    }

    struct Offer: Equatable {
        let album: Album
        var phase: Phase
        /// Asked before: it can be told never to ask for this album again.
        let isRepeat: Bool
    }

    @Published private(set) var offer: Offer?
    /// The cover picker, opened when the cover found isn't sure.
    @Published var picker: Album?

    private weak var libraryVM: LibraryViewModel?
    private var observer: AnyCancellable?
    private var search: Task<Void, Never>?
    /// Albums asked about since launch: not again until the next.
    private var asked = Set<String>()

    private static let countsKey = "missingCover.askedCounts"
    private static let neverKey = "missingCover.neverAsk"

    private init() {}

    func start(libraryVM: LibraryViewModel) {
        guard observer == nil else { return }
        self.libraryVM = libraryVM
        // A few seconds into a song that plays (not the one restored at
        // launch, paused), and not while skipping through.
        let player = MusicPlayerService.shared
        observer = player.$currentSong
            .combineLatest(player.$isPlaying)
            .filter { $0.1 }
            .map(\.0)
            .removeDuplicates { $0?.id == $1?.id }
            .debounce(for: .seconds(3), scheduler: RunLoop.main)
            .sink { [weak self] song in
                guard MusicPlayerService.shared.isPlaying else { return }
                self?.consider(song)
            }
    }

    private static func key(of album: Album) -> String {
        album.id.singleSongID?.uuidString ?? album.id.pinKey.lowercased()
    }

    private func consider(_ song: Song?) {
        guard let song, let libraryVM, offer == nil || offer?.phase == .offer else { return }
        // A server's covers come later; a mashup's is made with it.
        guard song.sourceKind != .subsonic, song.mashup == nil,
              ArtworkStore.data(for: song.id) == nil,
              let album = libraryVM.album(containing: song),
              !album.artist.isEmpty, album.artist != "Unknown Artist" else { return }
        let key = Self.key(of: album)
        let defaults = UserDefaults.standard
        guard !asked.contains(key),
              !(defaults.stringArray(forKey: Self.neverKey) ?? []).contains(key),
              album.songs.allSatisfy({ ArtworkStore.data(for: $0.id) == nil }) else { return }
        asked.insert(key)
        var counts = defaults.dictionary(forKey: Self.countsKey) as? [String: Int] ?? [:]
        let times = counts[key, default: 0]
        counts[key] = times + 1
        defaults.set(counts, forKey: Self.countsKey)
        offer = Offer(album: album, phase: .offer, isRepeat: times > 0)
    }

    func find() {
        guard let album = offer?.album else { return }
        offer?.phase = .searching
        search = Task {
            let found = await CoverFinder.find(for: album)
            guard !Task.isCancelled, offer?.album == album else { return }
            if let found, let image = UIImage(data: found) {
                ArtworkStore.replaceByHand(found, for: album.songs.map(\.id))
                libraryVM?.objectWillChange.send()
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                withAnimation(.smooth(duration: 0.35)) { offer?.phase = .found(image) }
            } else {
                offer = nil
                picker = album
            }
        }
    }

    /// The search stopped, or the cover it set taken away.
    func cancel() {
        search?.cancel()
        if let offer, case .found = offer.phase {
            ArtworkStore.restore(Dictionary(uniqueKeysWithValues: offer.album.songs.map { ($0.id, Data()) }))
            libraryVM?.objectWillChange.send()
        }
        offer = nil
    }

    func later() {
        offer = nil
    }

    func neverAsk() {
        guard let album = offer?.album else { return }
        var never = UserDefaults.standard.stringArray(forKey: Self.neverKey) ?? []
        never.append(Self.key(of: album))
        UserDefaults.standard.set(never, forKey: Self.neverKey)
        offer = nil
    }

    /// The cover kept: the card goes.
    func done() {
        offer = nil
    }
}

/// An album's cover on Spotify, when there's no doubt it's the one. On
/// the main actor, like the picker's helpers it uses; the requests and
/// their decoding still run off it.
@MainActor
enum CoverFinder {
    static func find(for album: Album) async -> Data? {
        let title = album.isSingle ? (album.songs.first?.title ?? album.title) : album.title
        if let release = await release(titled: title, by: album.artist),
           let data = try? await SpotifyCatalog.coverData(for: release) {
            return prepared(data)
        }
        // A single song: the track's own album.
        guard album.songs.count == 1, let song = album.songs.first,
              let tracks = try? await SpotifyCatalog.searchTracks("\(song.title) \(album.artist)", limit: 5) else { return nil }
        let artist = key(album.artist)
        let wanted = [key(song.title), key(plain(song.title))]
        guard let track = tracks.first(where: { track in
            wanted.contains(key(track.name)) || wanted.contains(key(plain(track.name)))
        }), key(track.artist).contains(artist), let url = track.coverURL else { return nil }
        for link in larger(url) {
            if let (data, response) = try? await URLSession.shared.data(from: link),
               (response as? HTTPURLResponse)?.statusCode == 200, let ready = prepared(data) {
                return ready
            }
        }
        return nil
    }

    /// The artist's release so titled: spelled the same first, else the
    /// same without "(Deluxe)", " - EP" and such.
    private static func release(titled title: String, by artistName: String) async -> SpotifyRelease? {
        guard let artists = try? await SpotifyCatalog.searchArtists(artistName),
              let artist = artists.first(where: { key($0.name) == key(artistName) }),
              let releases = try? await SpotifyCatalog.releases(of: artist) else { return nil }
        let exact = key(title)
        if let release = releases.first(where: { key($0.name) == exact }) { return release }
        let loose = key(plain(title))
        guard !loose.isEmpty else { return nil }
        return releases.first { key(plain($0.name)) == loose }
    }

    private static func key(_ text: String) -> String {
        SpotifyArtistSearch.key(text)
    }

    /// Without what's in brackets and an edition suffix.
    private static func plain(_ title: String) -> String {
        var text = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        for suffix in [" - single", " - ep", " - deluxe", " - remastered"] where text.lowercased().hasSuffix(suffix) {
            text = String(text.dropLast(suffix.count))
        }
        return text
    }

    /// A track's ~300 px cover at full size, then 640 px, then as given.
    private static func larger(_ url: URL) -> [URL] {
        let link = url.absoluteString
        guard link.contains("ab67616d00001e02") else { return [url] }
        return ["ab67616d000082c1", "ab67616d0000b273"].compactMap {
            URL(string: link.replacingOccurrences(of: "ab67616d00001e02", with: $0))
        } + [url]
    }

    private static func prepared(_ data: Data) -> Data? {
        UIImage(data: data).flatMap { SongEditorView.squareJPEG($0, maxSide: 1400) }
    }
}

/// The offer, at the top like the resume banner: out of the way, and gone
/// on its own.
struct MissingCoverBanner: View {
    @ObservedObject var prompt: MissingCoverPrompt
    /// Hidden while the player covers the app (it shows its own).
    var isHidden = false

    private var offer: MissingCoverPrompt.Offer? { isHidden ? nil : prompt.offer }

    var body: some View {
        Group {
            if let offer {
                card(offer)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: offer.phase) {
                        // Not in the way for long; a found cover is kept.
                        switch offer.phase {
                        case .offer:
                            try? await Task.sleep(for: .seconds(25))
                            if !Task.isCancelled { prompt.later() }
                        case .found:
                            try? await Task.sleep(for: .seconds(6))
                            if !Task.isCancelled { prompt.done() }
                        case .searching:
                            break
                        }
                    }
            }
        }
        .animation(.snappy(duration: 0.35), value: offer?.album.id)
        .animation(.smooth(duration: 0.3), value: offer?.phase)
        .padding(.top, offer == nil ? 0 : 8)
    }

    private func card(_ offer: MissingCoverPrompt.Offer) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                cover(offer.phase)
                VStack(alignment: .leading, spacing: 1) {
                    Text(caption(offer.phase))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                    Text(offer.album.title.titleDisplay)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if offer.phase == .searching {
                    ProgressView()
                        .transition(.opacity)
                }
            }

            switch offer.phase {
            case .offer:
                HStack(spacing: 10) {
                    wideButton("Later", action: prompt.later)
                    // Glass too: a cover's tint can be pale under white text.
                    Button(action: prompt.find) {
                        Label("Find Cover", systemImage: "magnifyingglass")
                            .font(.subheadline.weight(.bold))
                            .lineLimit(1)
                            .foregroundStyle(Color.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.glass)
                }
                if offer.isRepeat {
                    Button("Don’t Ask Again for This Album", action: prompt.neverAsk)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                }
            case .searching:
                wideButton("Cancel", action: prompt.cancel)
            case .found:
                wideButton("Undo", action: prompt.cancel)
            }
        }
        .padding(14)
        .frame(maxWidth: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 28, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func wideButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
        .buttonStyle(.glass)
    }

    private func cover(_ phase: MissingCoverPrompt.Phase) -> some View {
        ZStack {
            Rectangle().fill(Color(uiColor: .tertiarySystemFill))
            if case let .found(image) = phase {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            } else {
                Image(systemName: "music.note")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
    }

    private func caption(_ phase: MissingCoverPrompt.Phase) -> LocalizedStringKey {
        switch phase {
        case .offer: "No Cover"
        case .searching: "Looking for the Cover…"
        case .found: "Cover Added"
        }
    }
}
