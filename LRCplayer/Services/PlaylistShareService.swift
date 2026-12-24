import Foundation
import UIKit
import Combine
import CryptoKit

// MARK: - Models

/// A playlist shared as a web page on VibePod's server.
struct SharedPlaylistLink: Codable, Identifiable, Equatable, Sendable {
    enum Mode: String, Codable, Sendable, CaseIterable {
        /// The page follows the playlist's changes.
        case live
        /// The page keeps the playlist as it was when shared.
        case fixed
    }

    let id: UUID
    var slug: String
    var url: String
    let playlistID: UUID
    var playlistName: String
    var mode: Mode
    /// The secret that lets this owner update or revoke the page.
    let token: String
    let createdAt: Date
    var updatedAt: Date
    /// What the server holds, so unchanged playlists are never sent again.
    var payloadHash: String?
    var coverHash: String?
    var views: Int?
    /// The name this page shows as "Shared by…", for this link only.
    var owner: String?

    var displayURL: String {
        url.replacingOccurrences(of: "https://", with: "")
    }
}

/// A song's Spotify counterpart (or the lack of one), for the page's
/// previews and its links to the other platforms.
struct SharedTrackMatch: Codable, Equatable, Sendable {
    /// `nil`: no Spotify version.
    var trackID: String?
    var name: String?
    var artist: String?
    var album: String?
    var durationMS: Int?
    var cover: String?
    /// The title and artist it was found for: an edited song is matched again.
    var signature: String
    var date: Date
    /// The matcher that decided it: songs a stricter one missed are searched again.
    var version: Int?

    static let matcherVersion = 2

    init(track: SpotifyTrack?, signature: String) {
        trackID = track?.id
        name = track?.name
        artist = track?.artist
        album = track?.album
        durationMS = track?.durationMS
        cover = track?.coverURL?.absoluteString
        self.signature = signature
        date = Date()
        version = Self.matcherVersion
    }

    var track: SpotifyTrack? {
        guard let trackID else { return nil }
        return SpotifyTrack(
            id: trackID,
            uri: "spotify:track:\(trackID)",
            name: name ?? "",
            artist: artist ?? "",
            album: album ?? "",
            durationMS: durationMS ?? 0,
            year: nil,
            coverURL: cover.flatMap(URL.init(string:))
        )
    }
}

/// A song's Apple Music ID (or the lack of one). This device finds it:
/// Safari on iPhone can't search iTunes from the page, and iTunes refuses
/// the server.
struct SharedAppleMatch: Codable, Equatable, Sendable {
    var trackID: Int?
    var signature: String
    var date: Date
}

/// Where a shared song's cover comes from. Spotify's unless the owner
/// picks another for that song.
enum SharedCoverSource: String, Codable, Sendable, CaseIterable {
    case spotify, appleMusic, bandcamp, library
}

/// A cover picked instead of Spotify's: a copy the app sends to the page,
/// named by its SHA-256.
struct SharedCoverChoice: Codable, Equatable, Sendable {
    var source: SharedCoverSource
    var hash: String
}

enum PlaylistShareError: LocalizedError {
    case taken, invalidAddress, rateLimited, tooLarge, notFound, playlistMissing, incomplete, network

    var errorDescription: String? {
        switch self {
        case .taken: String(localized: "This address is already taken.")
        case .invalidAddress: String(localized: "This address can’t be used.")
        case .rateLimited: String(localized: "Too many links created recently. Try again later.")
        case .tooLarge: String(localized: "This playlist is too large to be shared.")
        case .notFound: String(localized: "This link no longer exists.")
        case .playlistMissing: String(localized: "This playlist is no longer in your library.")
        case .incomplete: String(localized: "Some songs in this playlist aren’t on this device. Update the page from the device that has them.")
        case .network: String(localized: "The server couldn’t be reached.")
        }
    }
}

// MARK: - Service

/// Shared playlists: their links (synced across the owner's devices with
/// the settings), their Spotify matches and the requests to VibePod's server.
@MainActor
final class PlaylistShareService: ObservableObject {
    static let shared = PlaylistShareService()
    static let server = URL(string: "https://vibepod.pages.dev")!
    static let storeKey = "sharedPlaylistLinks"
    /// The single name every page used to show.
    private static let legacyOwnerKey = "sharedPlaylistOwner"

    @Published private(set) var links: [SharedPlaylistLink] = []
    /// Matches picked by hand, by song ID.
    @Published private(set) var choices: [String: SharedTrackMatch] = [:]
    /// Covers picked by hand instead of Spotify's, by song ID.
    @Published private(set) var coverChoices: [String: SharedCoverChoice] = [:]
    /// Songs whose picked cover is being fetched.
    @Published private(set) var fetchingCovers: Set<UUID> = []
    /// Links with a request in flight.
    @Published private(set) var pending: Set<UUID> = []
    /// Links the server no longer has (revoked from elsewhere).
    @Published private(set) var gone: Set<UUID> = []

    /// Matches found automatically, by song ID (this device only).
    private var cache: [String: SharedTrackMatch] = [:]
    /// Apple Music IDs, by song ID (this device only).
    private var appleCache: [String: SharedAppleMatch] = [:]
    private var appleTask: Task<Void, Never>?
    private var appleAgain = false
    private var lastStoredValue: String?
    private weak var libraryVM: LibraryViewModel?
    private var cancellables = Set<AnyCancellable>()
    private var liveTask: Task<Void, Never>?
    private var liveAgain = false

    private struct Store: Codable {
        var links: [SharedPlaylistLink]
        var choices: [String: SharedTrackMatch]
        /// Missing in stores from before covers could be picked.
        var covers: [String: SharedCoverChoice]?
    }

    private init() {
        loadStore()
        loadCache()
        loadAppleCache()
        // Settings sync writes the store from the owner's other devices.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.loadStore() }
            .store(in: &cancellables)
    }

    func links(for playlistID: UUID) -> [SharedPlaylistLink] {
        links.filter { $0.playlistID == playlistID }
    }

    /// Keeps the live pages up to date: after each change to the library,
    /// and once at launch for the changes made while offline.
    func start(libraryVM: LibraryViewModel) {
        guard self.libraryVM == nil else { return }
        self.libraryVM = libraryVM
        libraryVM.$playlists.map { _ in () }
            .merge(with: libraryVM.$songs.map { _ in () })
            .debounce(for: .seconds(8), scheduler: RunLoop.main)
            .sink { [weak self] in
                self?.pushLiveLinks()
                self?.resolveAppleMatches()
            }
            .store(in: &cancellables)
    }

    private func pushLiveLinks() {
        guard links.contains(where: { $0.mode == .live }) else { return }
        guard liveTask == nil else {
            liveAgain = true
            return
        }
        liveTask = Task {
            for link in links where link.mode == .live && !gone.contains(link.id) {
                try? await push(link)
            }
            liveTask = nil
            if liveAgain {
                liveAgain = false
                pushLiveLinks()
            }
        }
    }

    // MARK: Covers

    func coverSource(for song: Song) -> SharedCoverSource {
        coverChoices[song.id.uuidString]?.source ?? .spotify
    }

    /// The cover the page shows for the song, for the list of matches.
    func coverURL(for song: Song) -> URL? {
        guard let choice = coverChoices[song.id.uuidString] else { return match(for: song)?.track?.coverURL }
        let file = Self.coverFile(choice.hash)
        // Picked on another device: the page has it.
        return FileManager.default.fileExists(atPath: file.path) ? file : Self.server.appendingPathComponent("t/\(choice.hash).jpg")
    }

    /// `false` when that source doesn't have the song.
    func chooseCover(_ source: SharedCoverSource, for song: Song) async -> Bool {
        let id = song.id.uuidString
        guard source != .spotify else {
            guard coverChoices[id] != nil else { return true }
            coverChoices[id] = nil
            saveStore()
            pushLiveLinks()
            return true
        }
        guard fetchingCovers.insert(song.id).inserted else { return true }
        defer { fetchingCovers.remove(song.id) }
        guard let image = await coverImage(from: source, for: song),
              let data = Self.squareJPEG(image, side: 400) else { return false }
        let hash = Self.hash(of: data)
        let file = Self.coverFile(hash)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: file, options: .atomic)) != nil else { return false }
        coverChoices[id] = SharedCoverChoice(source: source, hash: hash)
        saveStore()
        pushLiveLinks()
        return true
    }

    private func coverImage(from source: SharedCoverSource, for song: Song) async -> UIImage? {
        switch source {
        case .spotify:
            return nil
        case .library:
            return await ArtworkImageCache.shared.image(for: song.artworkSource, points: 200)
        case .appleMusic:
            let query = SongQuery(song)
            for term in Self.appleTerms(for: query, spotifyArtist: match(for: song)?.artist) {
                guard case let .results(tracks) = await Self.searchApple(term, country: Locale.current.region?.identifier ?? "US") else { return nil }
                if let url = Self.bestMatch(in: tracks, for: query)?.coverURL { return await Self.image(at: url) }
            }
            return nil
        case .bandcamp:
            guard let url = await Self.bandcampCover(for: SongQuery(song), releasedAs: match(for: song)?.artist) else { return nil }
            return await Self.image(at: url)
        }
    }

    private nonisolated static func image(at url: URL) async -> UIImage? {
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return UIImage(data: data)
    }

    /// The same title by the same artist on Bandcamp, else nothing.
    private nonisolated static func bandcampCover(for query: SongQuery, releasedAs spotifyArtist: String?) async -> URL? {
        struct Body: Encodable {
            let search_text: String
            let search_filter = "t"
            let full_page = false
            let fan_id: String? = nil
        }
        struct Response: Decodable {
            struct Results: Decodable { let results: [Item] }
            struct Item: Decodable {
                let type: String?
                let name: String?
                let band_name: String?
                let album_name: String?
                let art_id: Int?
            }
            let auto: Results
        }
        let title = SpotifyMatcher.normalized(query.title)
        let cleanTitle = SpotifyMatcher.normalized(query.cleanTitle)
        let names = [query.artist, spotifyArtist ?? ""].filter { !$0.isEmpty }
        let artists = Set(names.map(SpotifyMatcher.normalized))
        for name in names {
            var request = URLRequest(url: URL(string: "https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(Body(search_text: "\(query.cleanTitle) \(name)"))
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let found = try? JSONDecoder().decode(Response.self, from: data) else { continue }
            let hits = found.auto.results.filter { item in
                let itemTitle = SpotifyMatcher.normalized(item.name ?? "")
                return item.type == "t" && item.art_id != nil && (itemTitle == title || itemTitle == cleanTitle)
                    && artists.contains(SpotifyMatcher.normalized(item.band_name ?? ""))
            }
            // The same song may be on several albums: this one's comes first.
            let album = SpotifyMatcher.normalized(query.album)
            let hit = hits.first { !album.isEmpty && SpotifyMatcher.normalized($0.album_name ?? "") == album } ?? hits.first
            if let art = hit?.art_id {
                // 700 px. The number is padded to ten digits; it goes past 32
                // bits, which "%d" would turn negative.
                return URL(string: "https://f4.bcbits.com/img/a\(String(format: "%010lld", Int64(art)))_16.jpg")
            }
        }
        return nil
    }

    private nonisolated static func coverFile(_ hash: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SharedCovers", isDirectory: true)
            .appendingPathComponent("\(hash).jpg")
    }

    /// Sends the picked covers the page lacks. One that fails goes with
    /// the next update.
    private func sendCovers(_ missing: [String]?, slug: String, token: String) async {
        for hash in missing ?? [] {
            guard let data = try? Data(contentsOf: Self.coverFile(hash)) else { continue }
            var request = URLRequest(url: Self.server.appendingPathComponent("/api/shares/\(slug)/covers/\(hash)"))
            request.httpMethod = "PUT"
            request.timeoutInterval = 30
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    // MARK: Matches

    static func signature(of song: Song) -> String {
        "\(SpotifyMatcher.normalized(song.title))|\(SpotifyMatcher.normalized(song.artist))"
    }

    /// The match the page uses: the owner's pick, else the automatic one.
    func match(for song: Song) -> SharedTrackMatch? {
        if let choice = choices[song.id.uuidString] { return choice }
        guard let cached = cache[song.id.uuidString], cached.signature == Self.signature(of: song) else { return nil }
        return cached
    }

    func isManual(_ song: Song) -> Bool {
        choices[song.id.uuidString] != nil
    }

    /// `nil` puts the song back on its automatic match.
    func choose(_ track: SpotifyTrack?, for song: Song, manual: Bool = true) {
        if manual {
            choices[song.id.uuidString] = SharedTrackMatch(track: track, signature: Self.signature(of: song))
        } else {
            choices[song.id.uuidString] = nil
        }
        saveStore()
    }

    /// Finds the songs' Spotify versions that aren't known yet. Songs not
    /// found are searched again after a week, or once the matcher improves.
    func resolveMatches(for songs: [Song], progress: ((Int, Int) -> Void)? = nil) async -> [UUID: [SpotifyTrack]] {
        var seen = Set<UUID>()
        let missing = songs.filter { song in
            guard seen.insert(song.id).inserted, choices[song.id.uuidString] == nil else { return false }
            guard let cached = cache[song.id.uuidString], cached.signature == Self.signature(of: song) else { return true }
            return cached.trackID == nil
                && ((cached.version ?? 1) < SharedTrackMatch.matcherVersion || cached.date.timeIntervalSinceNow < -7 * 86_400)
        }
        let total = missing.count
        progress?(0, total)
        guard total > 0 else { return [:] }

        var candidates: [UUID: [SpotifyTrack]] = [:]
        var done = 0
        var failed: [(UUID, SongQuery)] = []
        let songsByID = Dictionary(missing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let record = { (id: UUID, results: [SpotifyTrack]) in
            guard let song = songsByID[id] else { return }
            candidates[id] = results
            let best = Self.bestMatch(in: results, for: SongQuery(song))
            self.cache[id.uuidString] = SharedTrackMatch(track: best, signature: Self.signature(of: song))
            done += 1
            progress?(done, total)
        }
        let queries = missing.map { ($0.id, SongQuery($0)) }
        await withTaskGroup(of: (UUID, SongQuery, [SpotifyTrack]?).self) { group in
            var next = 0
            // Four searches at a time: Spotify answers 429 beyond that.
            while next < min(4, queries.count) {
                let (id, query) = queries[next]
                group.addTask { (id, query, try? await Self.search(query)) }
                next += 1
            }
            while let (id, query, results) = await group.next() {
                if let results { record(id, results) } else { failed.append((id, query)) }
                if next < queries.count {
                    let (id, query) = queries[next]
                    group.addTask { (id, query, try? await Self.search(query)) }
                    next += 1
                }
            }
        }
        // Searches Spotify refused (too many at once): again, one at a
        // time after a pause, instead of leaving the songs unmatched.
        for pause in [5, 20, 60] where !failed.isEmpty && !Task.isCancelled {
            try? await Task.sleep(for: .seconds(pause))
            var stillFailed: [(UUID, SongQuery)] = []
            for (id, query) in failed {
                if let results = try? await Self.search(query) {
                    record(id, results)
                } else {
                    stillFailed.append((id, query))
                }
            }
            failed = stillFailed
        }
        saveCache()
        return candidates
    }

    /// What the search sees of a song, off the main actor.
    struct SongQuery: Sendable {
        let title: String
        let artist: String
        let album: String
        let durationMS: Int

        init(_ song: Song) {
            title = song.title
            artist = song.artist
            album = song.album
            durationMS = Int(song.duration * 1000)
        }

        /// The title without its "(feat. …)" or "[Remastered]" parts, and the
        /// first artist only: Spotify's search finds more that way.
        var cleanTitle: String {
            title
                .replacingOccurrences(of: #"\([^)]*\)|\[[^\]]*\]"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)\s(feat\.?|ft\.?|featuring)\s.*$"#, with: "", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }

        var searchTerm: String {
            let firstArtist = artist
                .replacingOccurrences(of: #"(?i)\s*(,|&|\sfeat\.?\s|\sft\.?\s|\sfeaturing\s|\sx\s|\swith\s|\set\s).*$"#, with: "", options: .regularExpression)
            return "\(cleanTitle) \(firstArtist)"
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    nonisolated static func search(_ query: SongQuery) async throws -> [SpotifyTrack] {
        try await SpotifyCatalog.searchTracks(query.searchTerm, limit: 8)
    }

    /// The likeliest Spotify version, or `nil` when none is close enough:
    /// the same title and artist, at about the same length.
    nonisolated static func bestMatch(in tracks: [SpotifyTrack], for query: SongQuery) -> SpotifyTrack? {
        let scored = tracks.compactMap { track in score(track, for: query).map { (track, $0) } }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 5 else { return nil }
        return best.0
    }

    private nonisolated static func score(_ track: SpotifyTrack, for query: SongQuery) -> Int? {
        let title = SpotifyMatcher.normalized(query.title)
        let name = SpotifyMatcher.normalized(track.name)
        // "Song - Remastered 2011" is the song.
        let baseName = SpotifyMatcher.normalized(track.name.components(separatedBy: " - ").first ?? track.name)
        guard !title.isEmpty, !name.isEmpty else { return nil }

        var score: Int
        let sameTitle = title == name || title == baseName
        if sameTitle {
            score = 4
        } else if min(title.count, baseName.count) >= 3, title.contains(baseName) || baseName.contains(title) {
            score = 2
        } else {
            return nil
        }

        let gap = query.durationMS > 0 && track.durationMS > 0 ? abs(query.durationMS - track.durationMS) : nil
        let artist = SpotifyMatcher.normalized(query.artist)
        let trackArtists = track.artist.components(separatedBy: ", ").map(SpotifyMatcher.normalized).filter { $0.count >= 2 }
        if !artist.isEmpty, trackArtists.contains(where: { artist.contains($0) || $0.contains(artist) }) {
            score += 3
        } else {
            // Released under a project name ("Song a Day" for Jonathan Mann):
            // the same distinctive title at the same length to the second.
            let generic: Set<String> = ["intro", "outro", "interlude", "skit", "untitled", "prelude", "reprise", "bonus track", "hidden track"]
            guard sameTitle, title.count >= 4, !generic.contains(title), let gap, gap < 1_500 else { return nil }
        }

        if let gap {
            switch gap {
            case ..<2_500: score += 3
            case ..<7_000: score += 2
            case ..<15_000: break
            default: score -= 3
            }
        }
        if !query.album.isEmpty, SpotifyMatcher.normalized(query.album) == SpotifyMatcher.normalized(track.album) {
            score += 1
        }
        // A live take or a remix the local title doesn't mention.
        for word in ["live", "remix", "karaoke", "instrumental", "acoustic", "sped up", "slowed"]
        where name.contains(word) && !title.contains(word) {
            score -= 2
        }
        return score
    }

    // MARK: Apple Music

    func appleID(for song: Song) -> Int? {
        guard let cached = appleCache[song.id.uuidString], cached.signature == Self.signature(of: song) else { return nil }
        return cached.trackID
    }

    /// Finds, one search at a time in the background, the Apple Music IDs
    /// the shared playlists (and `extra`) lack, then updates the live pages
    /// that gained some. Songs not found are searched again after a week.
    func resolveAppleMatches(for extra: [Song] = []) {
        guard let libraryVM else { return }
        guard appleTask == nil else {
            appleAgain = true
            return
        }
        var seen = Set<UUID>()
        let shared = links.compactMap { libraryVM.playlist(withID: $0.playlistID) }.flatMap { libraryVM.songs(in: $0) }
        let missing = (extra + shared).filter { song in
            guard seen.insert(song.id).inserted else { return false }
            guard let cached = appleCache[song.id.uuidString], cached.signature == Self.signature(of: song) else { return true }
            return cached.trackID == nil && cached.date.timeIntervalSinceNow < -7 * 86_400
        }
        guard !missing.isEmpty else { return }
        let country = Locale.current.region?.identifier ?? "US"
        appleTask = Task {
            var found = false
            var limit = AppleSearchLimit()
            searching: for (index, song) in missing.enumerated() {
                if Task.isCancelled { break }
                let query = SongQuery(song)
                var result: SharedAppleMatch?
                for term in Self.appleTerms(for: query, spotifyArtist: match(for: song)?.artist) {
                    guard await limit.wait() else { break searching }
                    switch await Self.searchApple(term, country: country) {
                    case let .results(tracks):
                        if let best = Self.bestMatch(in: tracks, for: query), let id = Int(best.id) {
                            result = SharedAppleMatch(trackID: id, signature: Self.signature(of: song), date: Date())
                        }
                    case .limited:
                        // Not recorded: searched again next time.
                        limit.refused()
                        if limit.givesUp { break searching }
                        continue searching
                    case .failed:
                        continue searching
                    }
                    if result != nil { break }
                }
                appleCache[song.id.uuidString] = result ?? SharedAppleMatch(trackID: nil, signature: Self.signature(of: song), date: Date())
                found = found || result != nil
                // Long runs reach the pages as they go.
                if index % 20 == 19 {
                    saveAppleCache()
                    if found { pushLiveLinks() }
                    found = false
                }
            }
            saveAppleCache()
            appleTask = nil
            if found { pushLiveLinks() }
            if appleAgain {
                appleAgain = false
                resolveAppleMatches()
            }
        }
    }

    /// iTunes allows about twenty searches a minute from a device, shared
    /// with the artist photos: fifteen at most here, and after a refusal,
    /// a minute's pause (three in a row ends the run).
    private struct AppleSearchLimit {
        private var calls: [Date] = []
        private var refusals = 0

        mutating func wait() async -> Bool {
            calls.removeAll { $0.timeIntervalSinceNow < -60 }
            if calls.count >= 15, let oldest = calls.first {
                try? await Task.sleep(for: .seconds(60 + oldest.timeIntervalSinceNow + 1))
            }
            if Task.isCancelled { return false }
            calls.append(Date())
            return true
        }

        mutating func refused() {
            refusals += 1
            calls = Array(repeating: Date(), count: 15)
        }

        var givesUp: Bool { refusals >= 3 }
    }

    private enum AppleSearchResult: Sendable {
        case results([SpotifyTrack])
        case limited
        case failed
    }

    /// The title and artist, then the Spotify artist ("Song a Day"), then
    /// the title alone: iTunes search is loose, and the match checks the
    /// artist anyway.
    private nonisolated static func appleTerms(for query: SongQuery, spotifyArtist: String?) -> [String] {
        let title = query.cleanTitle.isEmpty ? query.title : query.cleanTitle
        var terms = [query.searchTerm]
        if let spotifyArtist, !spotifyArtist.isEmpty, SpotifyMatcher.normalized(spotifyArtist) != SpotifyMatcher.normalized(query.artist) {
            terms.append("\(title) \(spotifyArtist)")
        }
        terms.append(title)
        var seen = Set<String>()
        return terms.filter { seen.insert($0.lowercased()).inserted }
    }

    /// Apple Music IDs another device found are on the page: this one takes
    /// them instead of searching iTunes again, and its update keeps them.
    private func adoptAppleIDs(from page: PageResponse, for songs: [Song]) {
        let unknown = songs.filter { appleCache[$0.id.uuidString]?.signature != Self.signature(of: $0) }
        guard !unknown.isEmpty else { return }
        var ids: [String: Int] = [:]
        for track in page.playlist.tracks {
            guard let id = track.ap.flatMap(Int.init) else { continue }
            ids[track.signature] = id
        }
        var adopted = false
        for song in unknown {
            let signature = Self.signature(of: song)
            guard let id = ids[signature] else { continue }
            appleCache[song.id.uuidString] = SharedAppleMatch(trackID: id, signature: signature, date: Date())
            adopted = true
        }
        if adopted { saveAppleCache() }
    }

    /// What the page shows now.
    private func currentPage(of link: SharedPlaylistLink) async -> PageResponse? {
        guard let (data, status) = try? await send("GET", "/api/shares/\(link.slug)", token: nil, body: Optional<[String: String]>.none),
              status == 200 else { return nil }
        return try? JSONDecoder().decode(PageResponse.self, from: data)
    }

    private struct PageResponse: Decodable {
        struct Playlist: Decodable { let tracks: [Track] }
        struct Track: Decodable {
            let t: String
            let a: String?
            let ap: String?

            /// The same as a song's.
            var signature: String { "\(SpotifyMatcher.normalized(t))|\(SpotifyMatcher.normalized(a ?? ""))" }
        }
        let playlist: Playlist
    }

    private nonisolated static func searchApple(_ term: String, country: String) async -> AppleSearchResult {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "25"),
            URLQueryItem(name: "country", value: country)
        ]
        struct Response: Decodable {
            struct Item: Decodable {
                let trackId: Int?
                let trackName: String?
                let artistName: String?
                let collectionName: String?
                let trackTimeMillis: Int?
                let artworkUrl100: String?
            }
            let results: [Item]
        }
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(from: url) else { return .failed }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 || status == 429 { return .limited }
        guard status == 200, let decoded = try? JSONDecoder().decode(Response.self, from: data) else { return .failed }
        return .results(decoded.results.compactMap { item in
            guard let id = item.trackId, let name = item.trackName else { return nil }
            return SpotifyTrack(
                id: String(id), uri: "", name: name, artist: item.artistName ?? "", album: item.collectionName ?? "",
                durationMS: item.trackTimeMillis ?? 0, year: nil,
                coverURL: item.artworkUrl100.flatMap { URL(string: $0.replacingOccurrences(of: "100x100", with: "600x600")) }
            )
        })
    }

    // MARK: Links

    func createLink(for playlist: Playlist, mode: SharedPlaylistLink.Mode, slug: String?, owner: String) async throws -> SharedPlaylistLink {
        guard let libraryVM else { throw PlaylistShareError.network }
        let owner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        let songs = libraryVM.songs(in: playlist)
        _ = await resolveMatches(for: songs)
        let payload = makePayload(for: playlist, songs: songs, mode: mode, owner: owner)
        let cover = await coverJPEG(for: playlist)
        let token = Self.makeToken()
        let body = RequestBody(payload: payload, cover: cover.map { .set($0.base64EncodedString()) } ?? .keep, slug: slug)
        let (data, status) = try await send("POST", "/api/shares", token: token, body: body)
        guard status == 201, let response = try? JSONDecoder().decode(ShareResponse.self, from: data) else {
            throw Self.error(for: status)
        }
        let now = Date()
        let link = SharedPlaylistLink(
            id: UUID(),
            slug: response.slug,
            url: response.url,
            playlistID: playlist.id,
            playlistName: playlist.name,
            mode: mode,
            token: token,
            createdAt: now,
            updatedAt: now,
            payloadHash: Self.hash(of: payload),
            coverHash: cover.map(Self.hash(of:)),
            views: 0,
            owner: owner
        )
        links.insert(link, at: 0)
        saveStore()
        await sendCovers(response.missingCovers, slug: link.slug, token: token)
        resolveAppleMatches()
        return link
    }

    /// Sends the playlist as it is now, unless the page already shows it.
    func push(_ link: SharedPlaylistLink, mode: SharedPlaylistLink.Mode? = nil, force: Bool = false) async throws {
        guard let libraryVM else { throw PlaylistShareError.network }
        guard let playlist = libraryVM.playlist(withID: link.playlistID) else { throw PlaylistShareError.playlistMissing }
        guard !pending.contains(link.id) else { return }
        pending.insert(link.id)
        defer { pending.remove(link.id) }

        let mode = mode ?? link.mode
        let songs = libraryVM.songs(in: playlist)
        let lacksSongs = songs.count < playlist.songs.count
        let page = lacksSongs ? await currentPage(of: link) : nil
        if lacksSongs {
            // Songs another device has and this one lacks, or a library still
            // loading: an incomplete view must never take songs off the page.
            // A song gone from every library, that the page doesn't list
            // either, is no reason to stop.
            let here = Set(songs.map(Self.signature(of:)))
            guard let page, !page.playlist.tracks.contains(where: { !here.contains($0.signature) }) else {
                if force { throw PlaylistShareError.incomplete }
                return
            }
        }
        _ = await resolveMatches(for: songs)
        if let page { adoptAppleIDs(from: page, for: songs) }
        var payload = makePayload(for: playlist, songs: songs, mode: mode, owner: link.owner ?? "")
        var payloadHash = Self.hash(of: payload)
        guard force || payloadHash != link.payloadHash else { return }
        // The Apple Music IDs another device found, read from the page only
        // when something is about to be sent (they mustn't be taken off it):
        // it was read again after every song played, for the songs no one
        // can match.
        if page == nil, songs.contains(where: { appleCache[$0.id.uuidString]?.signature != Self.signature(of: $0) }),
           let current = await currentPage(of: link) {
            adoptAppleIDs(from: current, for: songs)
            payload = makePayload(for: playlist, songs: songs, mode: mode, owner: link.owner ?? "")
            payloadHash = Self.hash(of: payload)
            guard force || payloadHash != link.payloadHash else { return }
        }

        // The cover only when it changed: it's most of the request.
        let cover = await coverJPEG(for: playlist)
        let coverHash = cover.map(Self.hash(of:))
        let coverChange: RequestBody.Cover
        if coverHash == link.coverHash {
            coverChange = .keep
        } else if let cover {
            coverChange = .set(cover.base64EncodedString())
        } else {
            coverChange = .remove
        }
        let body = RequestBody(payload: payload, cover: coverChange, slug: nil)
        let (data, status) = try await send("PUT", "/api/shares/\(link.slug)", token: link.token, body: body)
        guard status == 200 else {
            if status == 404 { gone.insert(link.id) }
            throw Self.error(for: status)
        }
        update(link.id) {
            $0.mode = mode
            $0.playlistName = playlist.name
            $0.payloadHash = payloadHash
            $0.coverHash = coverHash
            $0.updatedAt = Date()
        }
        await sendCovers((try? JSONDecoder().decode(ShareResponse.self, from: data))?.missingCovers, slug: link.slug, token: link.token)
    }

    /// Changes the name the page shows, and nothing else: a page that keeps
    /// a version keeps its songs.
    func setOwner(_ link: SharedPlaylistLink, to name: String) async throws {
        let owner = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard owner != link.owner else { return }
        pending.insert(link.id)
        defer { pending.remove(link.id) }
        let (_, status) = try await send("PUT", "/api/shares/\(link.slug)/byline", token: link.token, body: ["owner": owner])
        guard status == 200 else {
            if status == 404 { gone.insert(link.id) }
            throw Self.error(for: status)
        }
        update(link.id) { $0.owner = owner }
    }

    func rename(_ link: SharedPlaylistLink, to slug: String) async throws {
        pending.insert(link.id)
        defer { pending.remove(link.id) }
        let (data, status) = try await send("PATCH", "/api/shares/\(link.slug)", token: link.token, body: ["slug": slug])
        guard status == 200, let response = try? JSONDecoder().decode(RenameResponse.self, from: data) else {
            throw Self.error(for: status)
        }
        update(link.id) {
            $0.slug = response.slug
            $0.url = response.url
        }
    }

    /// Removes the page. A link the server no longer has is simply forgotten.
    func revoke(_ link: SharedPlaylistLink) async throws {
        pending.insert(link.id)
        defer { pending.remove(link.id) }
        let (_, status) = try await send("DELETE", "/api/shares/\(link.slug)", token: link.token, body: Optional<[String: String]>.none)
        guard status == 200 || status == 404 else { throw Self.error(for: status) }
        forget(link)
    }

    func forget(_ link: SharedPlaylistLink) {
        links.removeAll { $0.id == link.id }
        gone.remove(link.id)
        saveStore()
    }

    /// Views and the current address (renamed from another device).
    func refresh(_ link: SharedPlaylistLink) async {
        guard let (data, status) = try? await send("GET", "/api/shares/\(link.slug)/owner", token: link.token, body: Optional<[String: String]>.none) else { return }
        if status == 404 {
            gone.insert(link.id)
            return
        }
        guard status == 200, let info = try? JSONDecoder().decode(OwnerResponse.self, from: data) else { return }
        gone.remove(link.id)
        guard info.views != link.views || info.slug != link.slug else { return }
        update(link.id) {
            $0.views = info.views
            $0.slug = info.slug
            $0.url = info.url
        }
    }

    enum AddressState: Equatable { case unknown, checking, available, taken, invalid }

    nonisolated static func isValidAddress(_ slug: String) -> Bool {
        let reserved: Set<String> = ["api", "admin", "app", "www", "vibepod", "share", "shared", "help", "about", "new", "edit"]
        return slug.range(of: #"^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])$"#, options: .regularExpression) != nil
            && !slug.contains("--") && !reserved.contains(slug)
    }

    func checkAddress(_ slug: String) async -> AddressState {
        guard Self.isValidAddress(slug) else { return .invalid }
        guard let (data, status) = try? await send("GET", "/api/slugs/\(slug)", token: nil, body: Optional<[String: String]>.none),
              status == 200, let result = try? JSONDecoder().decode(SlugResponse.self, from: data) else { return .unknown }
        return result.available ? .available : (result.valid ? .taken : .invalid)
    }

    /// "50 Mix aléatoire" → "50-mix-aleatoire".
    nonisolated static func address(from name: String, maxLength: Int = 40) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var slug = ""
        for character in folded.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                slug.append(character)
            } else if !slug.isEmpty, slug.last != "-" {
                slug.append("-")
            }
        }
        return String(slug.prefix(maxLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The playlist's name as an address, numbered when it's taken; `nil`
    /// when the name doesn't make one or the server can't be reached.
    func suggestedAddress(for name: String) async -> String? {
        let base = Self.address(from: name)
        guard Self.isValidAddress(base) else { return nil }
        let short = Self.address(from: name, maxLength: 37)
        for candidate in [base, "\(short)-2", "\(short)-3"] where Self.isValidAddress(candidate) {
            switch await checkAddress(candidate) {
            case .available: return candidate
            case .taken: continue
            default: return nil
            }
        }
        return nil
    }

    private func update(_ id: UUID, _ change: (inout SharedPlaylistLink) -> Void) {
        guard let index = links.firstIndex(where: { $0.id == id }) else { return }
        change(&links[index])
        saveStore()
    }

    // MARK: Payload

    struct Payload: Encodable {
        let v = 1
        let name: String
        let description: String
        let owner: String
        let mode: String
        let color: String?
        let tracks: [Track]

        struct Track: Encodable {
            let t: String
            let a: String
            let al: String?
            let d: Int?
            let s: String?
            /// The Spotify artist, when it isn't the library's ("Song a Day"
            /// for Jonathan Mann): the page finds the song elsewhere with it.
            let sa: String?
            /// The Apple Music ID.
            let ap: String?
            let c: String?
        }
    }

    func makePayload(for playlist: Playlist, songs: [Song], mode: SharedPlaylistLink.Mode, owner: String) -> Payload {
        let tracks = songs.prefix(2000).map { song in
            let match = match(for: song)
            let cover = coverChoices[song.id.uuidString].map { "u:\($0.hash)" }
                ?? match?.cover.flatMap { $0.hasPrefix("https://i.scdn.co/image/") ? $0 : nil }
            let spotifyArtist = match?.trackID == nil ? nil : match?.artist.flatMap { artist in
                artist.isEmpty || SpotifyMatcher.normalized(artist) == SpotifyMatcher.normalized(song.artist) ? nil : artist
            }
            return Payload.Track(
                t: song.title,
                a: song.artist,
                al: song.album.isEmpty ? nil : song.album,
                d: song.duration > 0 ? Int(song.duration * 1000) : nil,
                s: match?.trackID,
                sa: spotifyArtist,
                ap: appleID(for: song).map(String.init),
                c: cover
            )
        }
        let color = PlaylistDetailViewController.accentColor(for: playlist, firstSong: songs.first)
        return Payload(
            name: playlist.name,
            description: playlist.description,
            owner: owner,
            mode: mode.rawValue,
            color: color.shareHex,
            tracks: Array(tracks)
        )
    }

    /// The playlist's cover, 600 px square.
    private func coverJPEG(for playlist: Playlist) async -> Data? {
        guard let source = libraryVM?.playlistArtwork(playlist),
              let image = await ArtworkImageCache.shared.image(for: source, points: 200) else { return nil }
        return Self.squareJPEG(image, side: 600)
    }

    private static func squareJPEG(_ image: UIImage, side: CGFloat) -> Data? {
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let square = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let scale = max(size.width / image.size.width, size.height / image.size.height)
            let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2, width: drawn.width, height: drawn.height))
        }
        return square.jpegData(compressionQuality: 0.82)
    }

    // MARK: Requests

    private struct RequestBody: Encodable {
        enum Cover { case keep, remove, set(String) }
        let payload: Payload
        let cover: Cover
        let slug: String?

        enum CodingKeys: String, CodingKey { case payload, cover, slug }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(payload, forKey: .payload)
            switch cover {
            case .keep: break
            case .remove: try container.encodeNil(forKey: .cover)
            case let .set(base64): try container.encode(base64, forKey: .cover)
            }
            try container.encodeIfPresent(slug, forKey: .slug)
        }
    }

    private struct ShareResponse: Decodable { let slug: String; let url: String; let missingCovers: [String]? }
    private struct RenameResponse: Decodable { let slug: String; let url: String }
    private struct OwnerResponse: Decodable { let slug: String; let url: String; let views: Int }
    private struct SlugResponse: Decodable { let available: Bool; let valid: Bool }

    private func send<Body: Encodable>(_ method: String, _ path: String, token: String?, body: Body?) async throws -> (Data, Int) {
        var request = URLRequest(url: Self.server.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 30
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            throw PlaylistShareError.network
        }
    }

    private static func error(for status: Int) -> PlaylistShareError {
        switch status {
        case 409: .taken
        case 400: .invalidAddress
        case 429: .rateLimited
        case 413: .tooLarge
        case 404: .notFound
        default: .network
        }
    }

    private static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func hash(of payload: Payload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return hash(of: (try? encoder.encode(payload)) ?? Data())
    }

    private static func hash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Storage

    private func loadStore() {
        let value = UserDefaults.standard.string(forKey: Self.storeKey)
        guard value != lastStoredValue else { return }
        lastStoredValue = value
        guard let data = value?.data(using: .utf8), let store = try? JSONDecoder().decode(Store.self, from: data) else {
            if value == nil { links = []; choices = [:]; coverChoices = [:] }
            return
        }
        var loaded = store.links
        let migrated = Self.migrateOwners(&loaded)
        if links != loaded { links = loaded }
        if choices != store.choices { choices = store.choices }
        if coverChoices != store.covers ?? [:] { coverChoices = store.covers ?? [:] }
        if migrated { saveStore() }
    }

    /// Links from when one name went on every page: the latest, the one it
    /// was typed for, keeps it; the others show none. The old setting stays,
    /// so a device that migrates later reaches the same result.
    private static func migrateOwners(_ links: inout [SharedPlaylistLink]) -> Bool {
        guard links.contains(where: { $0.owner == nil }) else { return false }
        let legacy = UserDefaults.standard.string(forKey: legacyOwnerKey) ?? ""
        let latest = links.filter { $0.owner == nil }.max { $0.createdAt < $1.createdAt }?.id
        for index in links.indices where links[index].owner == nil {
            links[index].owner = links[index].id == latest ? legacy : ""
        }
        return true
    }

    private func saveStore() {
        guard let data = try? JSONEncoder().encode(Store(links: links, choices: choices, covers: coverChoices)),
              let value = String(data: data, encoding: .utf8) else { return }
        lastStoredValue = value
        UserDefaults.standard.set(value, forKey: Self.storeKey)
    }

    private static var cacheURL: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return folder.appendingPathComponent("SharedPlaylistMatches.json")
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: Self.cacheURL),
              let cache = try? JSONDecoder().decode([String: SharedTrackMatch].self, from: data) else { return }
        self.cache = cache
    }

    private func saveCache() {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.cacheURL, options: .atomic)
    }

    private static var appleCacheURL: URL {
        cacheURL.deletingLastPathComponent().appendingPathComponent("SharedPlaylistAppleMatches.json")
    }

    private func loadAppleCache() {
        guard let data = try? Data(contentsOf: Self.appleCacheURL),
              let cache = try? JSONDecoder().decode([String: SharedAppleMatch].self, from: data) else { return }
        appleCache = cache
    }

    private func saveAppleCache() {
        guard let data = try? JSONEncoder().encode(appleCache) else { return }
        try? FileManager.default.createDirectory(at: Self.appleCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.appleCacheURL, options: .atomic)
    }
}

private extension UIColor {
    var shareHex: String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let clamp = { (value: CGFloat) in Int((min(max(value, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", clamp(red), clamp(green), clamp(blue))
    }
}
