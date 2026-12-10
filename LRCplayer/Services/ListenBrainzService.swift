import Foundation
import Observation
import Security
import UIKit

// MARK: - Feature

/// ListenBrainz, MetaBrainz's open listening database: VibePod's plays sent
/// to the account, the account's plays brought into the stats, and your
/// listening set next to everyone's. Behind a hidden setting for now.
enum ListenBrainzFeature {
    /// For everyone now: the account is optional, in Settings › Extras.
    static let isEnabled = true

    static let site = URL(string: "https://listenbrainz.org")!
    /// Where the account's user token is shown.
    static let tokenPage = URL(string: "https://listenbrainz.org/settings/")!

    static func profile(_ user: String) -> URL {
        site.appending(path: "user/\(user)/")
    }

    static func page(for entity: ListenBrainzEntity) -> URL? {
        switch entity.kind {
        case .artist: entity.mbid.map { site.appending(path: "artist/\($0)/") }
        case .album: entity.mbid.map { site.appending(path: "album/\($0)/") }
        case .song: entity.mbid.map { URL(string: "https://musicbrainz.org/recording/\($0)")! }
        }
    }

    /// A release's front cover, from the Cover Art Archive.
    static func cover(_ releaseMBID: String) -> URL? {
        URL(string: "https://coverartarchive.org/release/\(releaseMBID)/front-250")
    }
}

/// The periods ListenBrainz computes its stats for.
enum ListenBrainzRange: String, CaseIterable, Hashable, Sendable {
    case week = "this_week"
    case month = "this_month"
    case year = "this_year"
    case allTime = "all_time"

    var label: String {
        switch self {
        case .week: String(localized: "Week")
        case .month: String(localized: "Month")
        case .year: String(localized: "Year")
        case .allTime: String(localized: "All Time")
        }
    }

    /// The same period in VibePod's own stats.
    var local: ListeningStatsTimeRange {
        switch self {
        case .week: .week
        case .month: .month
        case .year: .year
        case .allTime: .allTime
        }
    }

    /// Where the period starts, as ListenBrainz counts it (weeks from
    /// Monday, in UTC).
    var start: Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.firstWeekday = 2
        switch self {
        case .week: return calendar.dateInterval(of: .weekOfYear, for: Date())?.start
        case .month: return calendar.dateInterval(of: .month, for: Date())?.start
        case .year: return calendar.dateInterval(of: .year, for: Date())?.start
        case .allTime: return nil
        }
    }
}

/// Whose figures a ranking shows: the account's on ListenBrainz, or
/// VibePod's stats.
enum ListenBrainzSource: String, Hashable, Sendable {
    case listenBrainz, vibePod
}

/// An artist, album or song of a ranking.
struct ListenBrainzEntity: Hashable, Identifiable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case artist, album, song
    }

    let kind: Kind
    let name: String
    /// The artist, for an album or a song.
    let artist: String
    /// Your plays, in the source and period it was ranked in.
    var count: Int
    /// Artist, release group or recording, when known.
    var mbid: String?
    var artistMBID: String?
    /// A release whose cover the Cover Art Archive has.
    var coverMBID: String?
    /// The library song (VibePod's own rankings).
    var songID: UUID?

    var id: String { "\(kind.rawValue)|\(mbid ?? name)|\(artist)" }
}

struct ListenBrainzListener: Hashable, Sendable {
    let name: String
    let count: Int
}

/// Who listens to an artist or album, everyone included.
struct ListenBrainzAudience: Sendable {
    /// The biggest listeners, most plays first.
    var top: [ListenBrainzListener]
    var totalListens: Int?
    var totalListeners: Int?
}

/// One of an artist's songs or albums, ranked by everyone's plays.
struct ListenBrainzGlobalItem: Hashable, Identifiable, Sendable {
    let mbid: String
    let name: String
    let coverMBID: String?
    let listens: Int
    let listeners: Int

    var id: String { mbid }
}

struct ListenBrainzTwin: Hashable, Identifiable, Sendable {
    let name: String
    /// 0 to 1.
    let similarity: Double

    var id: String { name }
}

struct ListenBrainzCountry: Hashable, Identifiable, Sendable {
    /// ISO 3166 alpha-2.
    let code: String
    let artists: Int
    let listens: Int

    var id: String { code }

    var flag: String {
        code.unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }.map(String.init).joined()
    }

    var name: String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }
}

struct ListenBrainzActivity: Hashable, Sendable {
    let start: Date
    let count: Int
}

enum ListenBrainzError: LocalizedError {
    case invalidToken
    /// ListenBrainz keeps some answers for signed-in users.
    case needsAccount
    case notFound
    case busy
    case unavailable

    var errorDescription: String? {
        switch self {
        case .invalidToken: String(localized: "This token isn’t valid. Copy it again from your ListenBrainz settings.")
        case .needsAccount: String(localized: "Connect your ListenBrainz account to see this.")
        case .notFound: String(localized: "Not found on ListenBrainz.")
        case .busy: String(localized: "ListenBrainz is busy. Try again in a moment.")
        case .unavailable: String(localized: "ListenBrainz can’t be reached right now.")
        }
    }
}

// MARK: - Client

/// The ListenBrainz and MusicBrainz APIs. Answers are decoded here, off the
/// main actor: some weigh over a megabyte.
actor ListenBrainzClient {
    static let shared = ListenBrainzClient()

    /// MusicBrainz asks every app to name itself and a contact.
    static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return "VibePod/\(version) ( https://github.com/tlfares/VibePod )"
    }()

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 25
        configuration.httpAdditionalHeaders = ["User-Agent": ListenBrainzClient.userAgent]
        return URLSession(configuration: configuration)
    }()

    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    /// MusicBrainz takes one request a second.
    private var nextMusicBrainz = Date.distantPast

    private static let segmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove("/")
        return set
    }()

    /// A path of escaped segments: "user/Violet&Red/listens".
    nonisolated static func path(_ segments: String...) -> String {
        segments.map { $0.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? $0 }.joined(separator: "/")
    }

    /// nil when ListenBrainz has nothing yet (stats not computed).
    func get<T: Decodable & Sendable>(_ type: T.Type, _ path: String, query: [String: String] = [:], body: Data? = nil, token: String? = nil) async throws -> T? {
        guard let data = try await data(path, query: query, body: body, token: token) else { return nil }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw ListenBrainzError.unavailable
        }
    }

    func data(_ path: String, query: [String: String] = [:], body: Data? = nil, token: String? = nil) async throws -> Data? {
        guard var components = URLComponents(string: "https://api.listenbrainz.org/1/" + path) else { throw ListenBrainzError.unavailable }
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw ListenBrainzError.unavailable }
        var request = URLRequest(url: url)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token {
            request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        }
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> Data? {
        for attempt in 0..<3 {
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                if Task.isCancelled || attempt == 2 { throw ListenBrainzError.unavailable }
                try await Task.sleep(for: .seconds(1 + attempt))
                continue
            }
            let http = response as? HTTPURLResponse
            switch http?.statusCode ?? 0 {
            case 200:
                return data
            case 204:
                return nil
            case 401:
                // Asked without a token: ListenBrainz keeps it for accounts.
                throw request.value(forHTTPHeaderField: "Authorization") == nil ? ListenBrainzError.needsAccount : ListenBrainzError.invalidToken
            case 404:
                throw ListenBrainzError.notFound
            case 429:
                // Its own count of seconds until the window resets.
                let wait = Double(http?.value(forHTTPHeaderField: "X-RateLimit-Reset-In") ?? "") ?? 2
                guard attempt < 2, wait <= 20 else { throw ListenBrainzError.busy }
                try await Task.sleep(for: .seconds(max(1, wait)))
            case 500...:
                guard attempt < 2 else { throw ListenBrainzError.unavailable }
                try await Task.sleep(for: .seconds(1 + attempt))
            default:
                throw ListenBrainzError.unavailable
            }
        }
        throw ListenBrainzError.busy
    }

    /// A MusicBrainz search ("artist", a Lucene query).
    func musicBrainz<T: Decodable & Sendable>(_ type: T.Type, _ entity: String, query: String, limit: Int = 5) async throws -> T {
        for attempt in 0..<2 {
            let slot = max(Date(), nextMusicBrainz)
            nextMusicBrainz = slot.addingTimeInterval(1.1)
            let wait = slot.timeIntervalSinceNow
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }

            var components = URLComponents(string: "https://musicbrainz.org/ws/2/\(entity)/")!
            components.queryItems = [
                URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "fmt", value: "json")
            ]
            var request = URLRequest(url: components.url!)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                return try decoder.decode(T.self, from: data)
            }
            // 503: over the rate; once more after a pause.
            if attempt == 0, status == 503 {
                nextMusicBrainz = Date().addingTimeInterval(2)
                continue
            }
            break
        }
        throw ListenBrainzError.busy
    }
}

// MARK: - Answers

struct LBEnvelope<T: Decodable & Sendable>: Decodable, Sendable {
    let payload: T
}

struct LBValidation: Decodable, Sendable {
    let valid: Bool?
    let userName: String?
}

struct LBStatItem: Decodable, Sendable {
    var artistName: String?
    var artistMbid: String?
    var artistMbids: [String]?
    var releaseGroupName: String?
    var releaseGroupMbid: String?
    var releaseName: String?
    var releaseMbid: String?
    var trackName: String?
    var recordingMbid: String?
    var caaReleaseMbid: String?
    var listenCount: Int?
}

struct LBStatsPayload: Decodable, Sendable {
    var artists: [LBStatItem]?
    var releaseGroups: [LBStatItem]?
    var recordings: [LBStatItem]?
    var totalArtistCount: Int?
    var totalReleaseGroupCount: Int?
    var totalRecordingCount: Int?
}

struct LBCount: Decodable, Sendable {
    let count: Int?
}

struct LBActivityPayload: Decodable, Sendable {
    struct Bar: Decodable, Sendable {
        let fromTs: Double
        let listenCount: Int?
    }

    let listeningActivity: [Bar]
}

struct LBArtistMapPayload: Decodable, Sendable {
    struct Country: Decodable, Sendable {
        let country: String?
        let artistCount: Int?
        let listenCount: Int?
    }

    let artistMap: [Country]
}

struct LBSimilarUser: Decodable, Sendable {
    let userName: String
    let similarity: Double?
}

struct LBListenersPayload: Decodable, Sendable {
    struct Listener: Decodable, Sendable {
        let userName: String
        let listenCount: Int?
    }

    let listeners: [Listener]?
    let totalListenCount: Int?
    let totalUserCount: Int?
}

struct LBPopularity: Decodable, Sendable {
    let artistMbid: String?
    let recordingMbid: String?
    let releaseGroupMbid: String?
    let totalListenCount: Int?
    let totalUserCount: Int?
}

struct LBTopRecording: Decodable, Sendable {
    let recordingMbid: String?
    let recordingName: String?
    let caaReleaseMbid: String?
    let totalListenCount: Int?
    let totalUserCount: Int?
}

struct LBTopReleaseGroup: Decodable, Sendable {
    struct Group: Decodable, Sendable {
        let name: String?
        let caaReleaseMbid: String?
    }

    let releaseGroupMbid: String?
    let releaseGroup: Group?
    let totalListenCount: Int?
    let totalUserCount: Int?
}

struct LBListensPayload: Decodable, Sendable {
    let listens: [LBListen]
}

struct LBListen: Decodable, Sendable {
    struct Metadata: Decodable, Sendable {
        var artistName: String?
        var trackName: String?
        var releaseName: String?
        var submissionClient: String?
        var duration: Double?

        private enum CodingKeys: String, CodingKey {
            case artistName, trackName, releaseName, additionalInfo
        }

        private enum InfoKeys: String, CodingKey {
            case submissionClient, durationMs, duration
        }

        /// Players write what they like in there: anything unexpected is
        /// left out rather than failing the page.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            artistName = try? container.decode(String.self, forKey: .artistName)
            trackName = try? container.decode(String.self, forKey: .trackName)
            releaseName = try? container.decode(String.self, forKey: .releaseName)
            if let info = try? container.nestedContainer(keyedBy: InfoKeys.self, forKey: .additionalInfo) {
                submissionClient = try? info.decode(String.self, forKey: .submissionClient)
                if let milliseconds = try? info.decode(Double.self, forKey: .durationMs) {
                    duration = milliseconds / 1000
                } else {
                    duration = try? info.decode(Double.self, forKey: .duration)
                }
            }
        }
    }

    let listenedAt: Double?
    let trackMetadata: Metadata?
}

struct MBReleaseGroupSearch: Decodable, Sendable {
    struct Group: Decodable, Sendable {
        let id: String
        let title: String
        let score: Int?
    }

    let releaseGroups: [Group]?

    enum CodingKeys: String, CodingKey {
        case releaseGroups = "release-groups"
    }
}

struct MBRecordingSearch: Decodable, Sendable {
    struct Recording: Decodable, Sendable {
        let id: String
        let title: String
        let score: Int?
    }

    let recordings: [Recording]?
}

struct MBArtistSearch: Decodable, Sendable {
    struct Artist: Decodable, Sendable {
        let id: String
        let name: String
        let score: Int?
    }

    let artists: [Artist]?
}

// MARK: - Service

@MainActor @Observable
final class ListenBrainzService {
    static let shared = ListenBrainzService()

    // MARK: Account

    private(set) var userName: String?
    /// VibePod's plays go to the account as they're recorded.
    private(set) var sendsListens: Bool
    /// The account's plays join the stats, like an imported history.
    private(set) var importsListens: Bool

    // MARK: Status

    private(set) var isSending = false
    private(set) var isPulling = false
    /// Plays read from ListenBrainz in the import under way.
    private(set) var pulledCount = 0
    private(set) var lastSent: Date?
    private(set) var lastPull: Date?
    /// What went wrong last, until it works again.
    private(set) var problem: String?

    var isConnected: Bool { userName != nil && token != nil }

    @ObservationIgnored private var token: String?
    @ObservationIgnored private let client = ListenBrainzClient.shared
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var sent: Set<UUID>?
    @ObservationIgnored private var nowPlayingSong: (id: UUID, at: Date)?
    @ObservationIgnored private var cache: [String: (date: Date, value: Any)] = [:]
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private enum Key {
        static let user = "listenBrainzUser"
        static let sends = "listenBrainzSends"
        static let imports = "listenBrainzImports"
        static let sendFrom = "listenBrainzSendFrom"
        static let newest = "listenBrainzNewest"
        static let backfillCursor = "listenBrainzBackfillCursor"
        static let backfillDone = "listenBrainzBackfillDone"
        static let package = "listenBrainzPackage"
        static let lastPull = "listenBrainzLastPull"
        static let lastSent = "listenBrainzLastSent"
        static let artistIDs = "listenBrainzArtistIDs"
    }

    /// The most a page of listens holds.
    private static let pageSize = 1000

    private init() {
        token = Keychain.read()
        userName = token == nil ? nil : defaults.string(forKey: Key.user)
        sendsListens = defaults.bool(forKey: Key.sends)
        importsListens = defaults.bool(forKey: Key.imports)
        lastPull = (defaults.object(forKey: Key.lastPull) as? Double).map { Date(timeIntervalSince1970: $0) }
        lastSent = (defaults.object(forKey: Key.lastSent) as? Double).map { Date(timeIntervalSince1970: $0) }

        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ListenBrainzService.shared.refresh() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: ImportedHistory.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ListenBrainzService.shared.importsDidChange() }
        })
    }

    // MARK: Hooks

    /// At launch: what's left to send goes, and new plays come in.
    static func startIfEnabled() {
        guard ListenBrainzFeature.isEnabled else { return }
        shared.refresh()
    }

    /// A play was recorded in the stats.
    static func playRecorded() {
        guard ListenBrainzFeature.isEnabled else { return }
        shared.scheduleSend()
    }

    /// A song started playing: shown as playing now on the profile.
    static func songStarted(_ song: Song) {
        guard ListenBrainzFeature.isEnabled else { return }
        shared.nowPlaying(song)
    }

    func refresh() {
        guard ListenBrainzFeature.isEnabled, isConnected else { return }
        scheduleSend(after: 1)
        Task { await pull() }
    }

    // MARK: Connecting

    func connect(token raw: String, sends: Bool, imports: Bool) async throws {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { throw ListenBrainzError.invalidToken }
        let answer = try await client.get(LBValidation.self, "validate-token", token: candidate)
        guard let answer, answer.valid == true, let name = answer.userName, !name.isEmpty else {
            throw ListenBrainzError.invalidToken
        }
        Keychain.write(candidate)
        token = candidate
        if userName != name { resetImportState() }
        userName = name
        defaults.set(name, forKey: Key.user)
        problem = nil
        cache.removeAll()
        setSendsListens(sends)
        setImportsListens(imports)
    }

    /// Plays already imported stay in the stats, as an import of their own.
    func disconnect() {
        sendTask?.cancel()
        Keychain.delete()
        token = nil
        userName = nil
        defaults.removeObject(forKey: Key.user)
        setSendsListens(false)
        importsListens = false
        defaults.set(false, forKey: Key.imports)
        resetImportState()
        sent = []
        saveSent()
        problem = nil
        cache.removeAll()
    }

    func setSendsListens(_ sends: Bool) {
        sendsListens = sends
        defaults.set(sends, forKey: Key.sends)
        // Only what's played from now on: plays made while sending was off
        // stay off the profile.
        if sends {
            if defaults.object(forKey: Key.sendFrom) == nil {
                defaults.set(Date().timeIntervalSince1970, forKey: Key.sendFrom)
            }
            scheduleSend(after: 1)
        } else {
            defaults.removeObject(forKey: Key.sendFrom)
            sendTask?.cancel()
        }
    }

    func setImportsListens(_ imports: Bool) {
        importsListens = imports
        defaults.set(imports, forKey: Key.imports)
        if imports { Task { await pull(force: true) } }
    }

    // MARK: Sending

    private var sendFrom: Date? {
        (defaults.object(forKey: Key.sendFrom) as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    /// Plays waiting to be sent.
    var pendingCount: Int {
        guard sendsListens, let sendFrom else { return 0 }
        return eligibleUnsent().filter { $0.timestamp >= sendFrom }.count
    }

    /// Plays from before sending was on, never sent.
    var pastCount: Int {
        guard sendsListens, let sendFrom else { return 0 }
        return eligibleUnsent().filter { $0.timestamp < sendFrom }.count
    }

    /// Sends the plays recorded before sending was turned on too.
    func sendPastListens() {
        guard sendsListens else { return }
        defaults.set(Date.distantPast.timeIntervalSince1970, forKey: Key.sendFrom)
        scheduleSend(after: 0)
    }

    func scheduleSend(after delay: Double = 4) {
        guard isConnected, sendsListens else { return }
        sendTask?.cancel()
        sendTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await self?.send()
        }
    }

    /// ListenBrainz counts a listen from half the song or four minutes,
    /// whichever comes first.
    private func eligibleUnsent() -> [ListeningStatsEntry] {
        let library = AppModel.shared.libraryService
        let sent = sentIDs()
        return ListeningStatsService.shared.ownEntries().filter { entry in
            guard !sent.contains(entry.id) else { return false }
            let length = library.song(withID: entry.songID)?.duration ?? 0
            let needed = length > 0 ? min(240, length / 2) : 30
            return entry.durationPlayed >= needed
        }
    }

    private func send() async {
        guard ListenBrainzFeature.isEnabled, sendsListens, let token, let sendFrom, !isSending else { return }
        var pending = eligibleUnsent().filter { $0.timestamp >= sendFrom }
        guard !pending.isEmpty else { return }
        isSending = true
        defer { isSending = false }
        while !pending.isEmpty, !Task.isCancelled {
            let batch = Array(pending.prefix(250))
            guard let body = listensBody(batch, type: batch.count == 1 ? "single" : "import") else { return }
            do {
                _ = try await client.data("submit-listens", body: body, token: token)
            } catch {
                report(error)
                return
            }
            var ids = sentIDs()
            ids.formUnion(batch.map(\.id))
            sent = ids
            saveSent()
            pending.removeFirst(batch.count)
            lastSent = Date()
            defaults.set(Date().timeIntervalSince1970, forKey: Key.lastSent)
        }
        problem = nil
    }

    private func nowPlaying(_ song: Song) {
        guard isConnected, sendsListens, let token, !PrivateListening.isOn else { return }
        // Once per song, unless it started again after it would have ended.
        if let last = nowPlayingSong, last.id == song.id, last.at.timeIntervalSinceNow > -max(song.duration, 60) { return }
        nowPlayingSong = (song.id, Date())
        guard let body = try? JSONSerialization.data(withJSONObject: [
            "listen_type": "playing_now",
            "payload": [["track_metadata": Self.metadata(title: song.title, artist: song.artist, album: song.album, duration: song.duration)]]
        ]) else { return }
        let client = client
        Task { _ = try? await client.data("submit-listens", body: body, token: token) }
    }

    private func listensBody(_ entries: [ListeningStatsEntry], type: String) -> Data? {
        let library = AppModel.shared.libraryService
        let listens: [[String: Any]] = entries.map { entry in
            let song = library.song(withID: entry.songID)
            // When it started: the play is recorded as it ends.
            let start = entry.timestamp.addingTimeInterval(-entry.durationPlayed)
            return [
                "listened_at": Int(start.timeIntervalSince1970),
                "track_metadata": Self.metadata(title: entry.title, artist: entry.artist, album: entry.album, duration: song?.duration ?? 0)
            ]
        }
        return try? JSONSerialization.data(withJSONObject: ["listen_type": type, "payload": listens])
    }

    private static func metadata(title: String, artist: String, album: String, duration: TimeInterval) -> [String: Any] {
        var info: [String: Any] = [
            "submission_client": "VibePod",
            "submission_client_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0",
            "media_player": "VibePod"
        ]
        if duration > 0 { info["duration_ms"] = Int(duration * 1000) }
        var metadata: [String: Any] = [
            "artist_name": artist,
            "track_name": title,
            "additional_info": info
        ]
        let trimmed = album.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, !LibraryIndex.unknownAlbumNames.contains(trimmed.lowercased()) {
            metadata["release_name"] = trimmed
        }
        return metadata
    }

    private static var sentFile: URL {
        URL.applicationSupportDirectory.appending(path: "ListenBrainz/sent.data")
    }

    private func sentIDs() -> Set<UUID> {
        if let sent { return sent }
        var ids = Set<UUID>()
        if let data = try? Data(contentsOf: Self.sentFile) {
            let count = data.count / 16
            ids.reserveCapacity(count)
            data.withUnsafeBytes { raw in
                for index in 0..<count {
                    ids.insert(UUID(uuid: raw.loadUnaligned(fromByteOffset: index * 16, as: uuid_t.self)))
                }
            }
        }
        sent = ids
        return ids
    }

    private func saveSent() {
        var data = Data(capacity: (sent?.count ?? 0) * 16)
        for id in sent ?? [] {
            withUnsafeBytes(of: id.uuid) { data.append(contentsOf: $0) }
        }
        let url = Self.sentFile
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: Importing

    private var packageID: UUID? {
        get { defaults.string(forKey: Key.package).flatMap(UUID.init) }
        set { defaults.set(newValue?.uuidString, forKey: Key.package) }
    }

    /// The import the account's plays are kept in.
    var package: ImportedHistoryPackage? {
        packageID.flatMap { ImportedHistory.shared.package($0) }
    }

    /// Brings in the plays newer than the last ones, then keeps going back
    /// through the history until its start (in steps, so an interrupted
    /// import picks up where it was).
    func pull(force: Bool = false) async {
        guard ListenBrainzFeature.isEnabled, importsListens, let user = userName, let token, !isPulling else { return }
        let backfillDone = defaults.bool(forKey: Key.backfillDone)
        if !force, backfillDone, let lastPull, lastPull.timeIntervalSinceNow > -1800 { return }
        isPulling = true
        pulledCount = 0
        defer { isPulling = false }
        do {
            var newest = defaults.object(forKey: Key.newest) as? Int
            if let known = newest {
                var cursor: Int?
                var fresh: [HistoryRawPlay] = []
                var top = known
                pages: while true {
                    let page = try await listens(of: user, before: cursor, token: token)
                    pulledCount += page.count
                    for listen in page {
                        let time = Int(listen.listenedAt ?? 0)
                        if time <= known { break pages }
                        top = max(top, time)
                        if let play = Self.play(listen) { fresh.append(play) }
                    }
                    guard page.count == Self.pageSize, let last = page.last?.listenedAt else { break }
                    cursor = Int(last)
                }
                await add(fresh)
                newest = top
                defaults.set(top, forKey: Key.newest)
            }
            if !backfillDone {
                var cursor = defaults.object(forKey: Key.backfillCursor) as? Int
                var chunk: [HistoryRawPlay] = []
                while true {
                    let page = try await listens(of: user, before: cursor, token: token)
                    pulledCount += page.count
                    if newest == nil {
                        let top = Int(page.first?.listenedAt ?? Date().timeIntervalSince1970)
                        newest = top
                        defaults.set(top, forKey: Key.newest)
                    }
                    chunk += page.compactMap(Self.play)
                    if let last = page.last?.listenedAt { cursor = Int(last) }
                    let finished = page.count < Self.pageSize
                    if finished || chunk.count >= 20_000 {
                        await add(chunk)
                        chunk = []
                        defaults.set(cursor, forKey: Key.backfillCursor)
                    }
                    if finished {
                        defaults.set(true, forKey: Key.backfillDone)
                        break
                    }
                }
            }
            lastPull = Date()
            defaults.set(Date().timeIntervalSince1970, forKey: Key.lastPull)
            problem = nil
        } catch {
            report(error)
        }
    }

    /// Starts the import over, from the first play of the account.
    func reimport() {
        if let id = packageID {
            packageID = nil
            ImportedHistory.shared.remove(id)
        }
        resetImportState()
        Task { await pull(force: true) }
    }

    private func listens(of user: String, before: Int?, token: String) async throws -> [LBListen] {
        var query = ["count": String(Self.pageSize)]
        if let before { query["max_ts"] = String(before) }
        let page = try await client.get(LBEnvelope<LBListensPayload>.self, ListenBrainzClient.path("user", user, "listens"), query: query, token: token)
        return page?.payload.listens ?? []
    }

    /// VibePod's own listens are left out: they're in the stats already.
    private static func play(_ listen: LBListen) -> HistoryRawPlay? {
        guard let metadata = listen.trackMetadata, let time = listen.listenedAt,
              metadata.submissionClient != "VibePod",
              let title = metadata.trackName?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              let artist = metadata.artistName?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return HistoryRawPlay(
            title: title,
            artist: artist,
            album: metadata.releaseName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            end: Date(timeIntervalSince1970: time),
            trackDuration: metadata.duration
        )
    }

    /// Adds plays to the account's import, its new songs linked to the
    /// library like any import's.
    private func add(_ plays: [HistoryRawPlay]) async {
        guard !plays.isEmpty else { return }
        let existing = package
        var package = existing ?? ImportedHistoryPackage(name: "ListenBrainz", service: .listenBrainz, tracks: [], aliases: [:], skipped: 0, plays: [])
        var index: [String: Int] = [:]
        for (position, track) in package.tracks.enumerated() {
            index[track.title + "\u{1F}" + track.artist] = position
        }
        // An interrupted import fetches its last pages again.
        struct Seen: Hashable { let track: Int32; let time: Double }
        var seen = Set(package.plays.map { Seen(track: $0.track, time: $0.time) })
        for play in plays {
            let key = play.title + "\u{1F}" + play.artist
            let position: Int
            if let found = index[key] {
                position = found
            } else {
                position = package.tracks.count
                index[key] = position
                package.tracks.append(.init(title: play.title, artist: play.artist, album: play.album, plays: 0, songID: nil, link: .missing))
            }
            let time = play.end.timeIntervalSinceReferenceDate
            guard seen.insert(Seen(track: Int32(position), time: time)).inserted else { continue }
            package.tracks[position].plays += 1
            if package.tracks[position].album.isEmpty { package.tracks[position].album = play.album }
            if let length = play.trackDuration, length > 0 {
                package.tracks[position].duration = max(package.tracks[position].duration ?? 0, length)
            }
            package.plays.append(.init(track: Int32(position), seconds: -1, time: time))
        }
        package.plays.sort { $0.time < $1.time }
        if let first = package.plays.first { package.firstPlay = Date(timeIntervalSinceReferenceDate: first.time) }
        if let last = package.plays.last { package.lastPlay = Date(timeIntervalSinceReferenceDate: last.time) }

        // The artists already linked by hand in other imports.
        let artists = Set(package.tracks.map(\.artist))
        let known = ImportedHistory.shared.knownAliases.filter { artists.contains($0.key) }
        package.aliases = known.merging(package.aliases) { $1 }

        let library = HistoryLibrarySong.snapshot()
        let tracks = package.tracks
        let aliases = package.aliases
        var matched = await Task.detached(priority: .utility) {
            HistoryMatcher(songs: library).match(tracks, aliases: aliases)
        }.value
        // Links decided by hand while matching ran are kept.
        if let current = self.package {
            for position in current.tracks.indices where position < matched.count && current.tracks[position].link.isSettled {
                matched[position].link = current.tracks[position].link
                matched[position].songID = current.tracks[position].songID
            }
        }
        package.tracks = matched
        if existing != nil, self.package != nil {
            ImportedHistory.shared.update(package)
        } else {
            packageID = package.id
            ImportedHistory.shared.add(package)
        }
    }

    /// The account's import deleted from the imports: importing is off.
    private func importsDidChange() {
        guard let id = packageID, ImportedHistory.shared.package(id) == nil else { return }
        packageID = nil
        resetImportState()
        importsListens = false
        defaults.set(false, forKey: Key.imports)
    }

    private func resetImportState() {
        for key in [Key.newest, Key.backfillCursor, Key.backfillDone, Key.lastPull] {
            defaults.removeObject(forKey: key)
        }
        lastPull = nil
    }

    private func report(_ error: Error) {
        if error is CancellationError { return }
        if case ListenBrainzError.invalidToken = error {
            problem = String(localized: "ListenBrainz refused the token. Connect again with the one in your ListenBrainz settings.")
        } else {
            problem = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: Reading

    /// Keeps answers a while: stats are computed once a day.
    private func cached<T>(_ key: String, for seconds: TimeInterval = 1800, _ load: () async throws -> T) async throws -> T {
        if let hit = cache[key], hit.date.timeIntervalSinceNow > -seconds, let value = hit.value as? T {
            return value
        }
        let value = try await load()
        cache[key] = (Date(), value)
        return value
    }

    /// A user's ranking for the period; nil when ListenBrainz hasn't computed
    /// it yet.
    func top(_ kind: ListenBrainzEntity.Kind, of user: String, range: ListenBrainzRange, count: Int = 10) async throws -> (items: [ListenBrainzEntity], total: Int?)? {
        let endpoint = switch kind {
        case .artist: "artists"
        case .album: "release-groups"
        case .song: "recordings"
        }
        let path = ListenBrainzClient.path("stats", "user", user, endpoint)
        return try await cached("top|\(path)|\(range.rawValue)|\(count)") {
            guard let payload = try await client.get(LBEnvelope<LBStatsPayload>.self, path, query: ["range": range.rawValue, "count": String(count)], token: token)?.payload else {
                return nil
            }
            switch kind {
            case .artist:
                let items = (payload.artists ?? []).compactMap { item -> ListenBrainzEntity? in
                    guard let name = item.artistName else { return nil }
                    return ListenBrainzEntity(kind: .artist, name: name, artist: "", count: item.listenCount ?? 0, mbid: item.artistMbid ?? item.artistMbids?.first, artistMBID: item.artistMbid ?? item.artistMbids?.first)
                }
                return (items: items, total: payload.totalArtistCount)
            case .album:
                let items = (payload.releaseGroups ?? []).compactMap { item -> ListenBrainzEntity? in
                    guard let name = item.releaseGroupName else { return nil }
                    return ListenBrainzEntity(kind: .album, name: name, artist: item.artistName ?? "", count: item.listenCount ?? 0, mbid: item.releaseGroupMbid, artistMBID: item.artistMbids?.first, coverMBID: item.caaReleaseMbid)
                }
                return (items: items, total: payload.totalReleaseGroupCount)
            case .song:
                let items = (payload.recordings ?? []).compactMap { item -> ListenBrainzEntity? in
                    guard let name = item.trackName else { return nil }
                    return ListenBrainzEntity(kind: .song, name: name, artist: item.artistName ?? "", count: item.listenCount ?? 0, mbid: item.recordingMbid, artistMBID: item.artistMbids?.first, coverMBID: item.caaReleaseMbid ?? item.releaseMbid)
                }
                return (items: items, total: payload.totalRecordingCount)
            }
        }
    }

    func listenCount(of user: String) async throws -> Int? {
        let path = ListenBrainzClient.path("user", user, "listen-count")
        return try await cached("count|\(path)", for: 300) {
            try await client.get(LBEnvelope<LBCount>.self, path, token: token)?.payload.count
        }
    }

    /// Plays per day (per month over a year, per year all time), for the
    /// period only.
    func activity(of user: String, range: ListenBrainzRange) async throws -> [ListenBrainzActivity] {
        let path = ListenBrainzClient.path("stats", "user", user, "listening-activity")
        return try await cached("activity|\(path)|\(range.rawValue)") {
            guard let bars = try await client.get(LBEnvelope<LBActivityPayload>.self, path, query: ["range": range.rawValue], token: token)?.payload.listeningActivity else { return [] }
            var result = bars.map { ListenBrainzActivity(start: Date(timeIntervalSince1970: $0.fromTs), count: $0.listenCount ?? 0) }
            // It answers with the period before too, to compare.
            if let start = range.start {
                result.removeAll { $0.start < start }
            } else if let first = result.firstIndex(where: { $0.count > 0 }) {
                result.removeFirst(first)
            }
            return result
        }
    }

    func countries(of user: String, range: ListenBrainzRange) async throws -> [ListenBrainzCountry] {
        let path = ListenBrainzClient.path("stats", "user", user, "artist-map")
        return try await cached("map|\(path)|\(range.rawValue)") {
            let map = try await client.get(LBEnvelope<LBArtistMapPayload>.self, path, query: ["range": range.rawValue], token: token)?.payload.artistMap ?? []
            return map.compactMap { country -> ListenBrainzCountry? in
                guard let code = country.country.flatMap(CountryCodes.alpha2) else { return nil }
                return ListenBrainzCountry(code: code, artists: country.artistCount ?? 0, listens: country.listenCount ?? 0)
            }
            .sorted { $0.listens > $1.listens }
        }
    }

    /// The users whose listening is closest, most alike first.
    func twins(of user: String) async throws -> [ListenBrainzTwin] {
        let path = ListenBrainzClient.path("user", user, "similar-users")
        return try await cached("twins|\(path)", for: 3600) {
            let users = try await client.get(LBEnvelope<[LBSimilarUser]>.self, path, token: token)?.payload ?? []
            return users.map { ListenBrainzTwin(name: $0.userName, similarity: $0.similarity ?? 0) }
                .sorted { $0.similarity > $1.similarity }
        }
    }

    /// The artists everyone played most last week.
    func trends() async throws -> [ListenBrainzEntity] {
        try await cached("trends", for: 3600) {
            let payload = try await client.get(LBEnvelope<LBStatsPayload>.self, "stats/sitewide/artists", query: ["range": "week", "count": "10"], token: token)?.payload
            return (payload?.artists ?? []).compactMap { item in
                guard let name = item.artistName else { return nil }
                let mbid = item.artistMbid ?? item.artistMbids?.first
                return ListenBrainzEntity(kind: .artist, name: name, artist: "", count: item.listenCount ?? 0, mbid: mbid, artistMBID: mbid)
            }
        }
    }

    /// The top listeners of an artist or album, and its totals.
    func audience(_ kind: ListenBrainzEntity.Kind, mbid: String, range: ListenBrainzRange = .allTime) async throws -> ListenBrainzAudience {
        let path = ListenBrainzClient.path("stats", kind == .artist ? "artist" : "release-group", mbid, "listeners")
        return try await cached("audience|\(path)|\(range.rawValue)", for: 3600) {
            let payload = try await client.get(LBEnvelope<LBListenersPayload>.self, path, query: ["range": range.rawValue], token: token)?.payload
            let top = (payload?.listeners ?? []).map { ListenBrainzListener(name: $0.userName, count: $0.listenCount ?? 0) }
                .sorted { $0.count > $1.count }
            return ListenBrainzAudience(top: top, totalListens: payload?.totalListenCount, totalListeners: payload?.totalUserCount)
        }
    }

    /// An artist's songs, most played by everyone first.
    /// Only with an account: ListenBrainz keeps these for signed-in users.
    func topSongs(ofArtist mbid: String) async throws -> [ListenBrainzGlobalItem] {
        guard token != nil else { return [] }
        let path = ListenBrainzClient.path("popularity", "top-recordings-for-artist", mbid)
        return try await cached("songs|\(path)", for: 3600) {
            let items = try await client.get([LBTopRecording].self, path, token: token) ?? []
            return items.compactMap { item in
                guard let id = item.recordingMbid, let name = item.recordingName else { return nil }
                return ListenBrainzGlobalItem(mbid: id, name: name, coverMBID: item.caaReleaseMbid, listens: item.totalListenCount ?? 0, listeners: item.totalUserCount ?? 0)
            }
        }
    }

    /// An artist's albums, most played by everyone first.
    /// Only with an account, like `topSongs(ofArtist:)`.
    func topAlbums(ofArtist mbid: String) async throws -> [ListenBrainzGlobalItem] {
        guard token != nil else { return [] }
        let path = ListenBrainzClient.path("popularity", "top-release-groups-for-artist", mbid)
        return try await cached("albums|\(path)", for: 3600) {
            let items = try await client.get([LBTopReleaseGroup].self, path, token: token) ?? []
            return items.compactMap { item in
                guard let id = item.releaseGroupMbid, let name = item.releaseGroup?.name else { return nil }
                return ListenBrainzGlobalItem(mbid: id, name: name, coverMBID: item.releaseGroup?.caaReleaseMbid, listens: item.totalListenCount ?? 0, listeners: item.totalUserCount ?? 0)
            }
        }
    }

    /// The artist's MusicBrainz ID, found by name (and kept). Among
    /// namesakes, the one most people listen to.
    func artistMBID(named name: String) async -> String? {
        let key = HistoryText.key(name)
        guard !key.isEmpty else { return nil }
        var known = defaults.dictionary(forKey: Key.artistIDs) as? [String: String] ?? [:]
        if let id = known[key] { return id.isEmpty ? nil : id }
        do {
            var found = try await searchArtist(name)
            // "A feat. B", "A & B": the first artist alone.
            if found == nil, let primary = Self.primaryArtist(name), primary != name {
                found = try await searchArtist(primary)
            }
            known = defaults.dictionary(forKey: Key.artistIDs) as? [String: String] ?? [:]
            known[key] = found ?? ""
            defaults.set(known, forKey: Key.artistIDs)
            return found
        } catch {
            return nil
        }
    }

    private func searchArtist(_ name: String) async throws -> String? {
        let result = try await client.musicBrainz(MBArtistSearch.self, "artist", query: "artist:\(Self.quoted(name))")
        let key = HistoryText.key(name)
        let artists = result.artists ?? []
        let exact = artists.filter { HistoryText.key($0.name) == key && ($0.score ?? 0) >= 80 }
        if exact.count > 1 {
            let body = try JSONSerialization.data(withJSONObject: ["artist_mbids": exact.map(\.id)])
            let popularity = (try? await client.get([LBPopularity].self, "popularity/artist", body: body)) ?? []
            let listeners = Dictionary(popularity.compactMap { item in item.artistMbid.map { ($0, item.totalUserCount ?? 0) } }, uniquingKeysWith: { max($0, $1) })
            return exact.max { (listeners[$0.id] ?? 0) < (listeners[$1.id] ?? 0) }?.id
        }
        if let only = exact.first { return only.id }
        if let best = artists.first, (best.score ?? 0) == 100, HistoryText.artistKeys(best.name).contains(key) { return best.id }
        return nil
    }

    /// An album found on MusicBrainz among the artist's, with everyone's
    /// plays (without an account, ListenBrainz doesn't list them).
    func album(named name: String, artistMBID: String) async -> ListenBrainzGlobalItem? {
        try? await cached("album|\(artistMBID)|\(HistoryText.key(name))", for: 86_400) {
            let result = try await client.musicBrainz(MBReleaseGroupSearch.self, "release-group", query: "releasegroup:\(Self.quoted(name)) AND arid:\(artistMBID)", limit: 10)
            let candidates = (result.releaseGroups ?? []).filter { Self.sameTitle($0.title, name) }
            return try await mostPlayed("release-group", candidates.map { ($0.id, $0.title) })
        }
    }

    /// A song found on MusicBrainz among the artist's: of its recordings
    /// (album, single, live…), the one most played.
    func song(named name: String, artistMBID: String, knownID: String? = nil) async -> ListenBrainzGlobalItem? {
        try? await cached("song|\(artistMBID)|\(knownID ?? HistoryText.key(name))", for: 86_400) {
            if let knownID {
                return try await mostPlayed("recording", [(knownID, name)])
            }
            let result = try await client.musicBrainz(MBRecordingSearch.self, "recording", query: "recording:\(Self.quoted(name)) AND arid:\(artistMBID)", limit: 50)
            let candidates = (result.recordings ?? []).filter { Self.sameTitle($0.title, name) }
            return try await mostPlayed("recording", candidates.map { ($0.id, $0.title) })
        }
    }

    private func mostPlayed(_ entity: String, _ candidates: [(id: String, title: String)]) async throws -> ListenBrainzGlobalItem? {
        guard !candidates.isEmpty else { return nil }
        let field = entity == "recording" ? "recording_mbids" : "release_group_mbids"
        let body = try JSONSerialization.data(withJSONObject: [field: candidates.map(\.id)])
        let counts = try await client.get([LBPopularity].self, "popularity/\(entity)", body: body) ?? []
        var plays: [String: (listens: Int, listeners: Int)] = [:]
        for item in counts {
            guard let id = item.recordingMbid ?? item.releaseGroupMbid, let listens = item.totalListenCount else { continue }
            plays[id] = (listens, item.totalUserCount ?? 0)
        }
        // The first (MusicBrainz's best match) among equals.
        let best = candidates.max { (plays[$0.id]?.listens ?? -1) < (plays[$1.id]?.listens ?? -1) }!
        guard let found = plays[best.id] else { return nil }
        return ListenBrainzGlobalItem(mbid: best.id, name: best.title, coverMBID: nil, listens: found.listens, listeners: found.listeners)
    }

    private static func sameTitle(_ a: String, _ b: String) -> Bool {
        if HistoryText.key(a) == HistoryText.key(b) { return true }
        let loose = HistoryText.looseTitle(b)
        return !loose.isEmpty && HistoryText.looseTitle(a) == loose
    }

    /// A phrase for MusicBrainz's search.
    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func primaryArtist(_ name: String) -> String? {
        let separators = [" feat.", " feat ", " ft.", " featuring ", " (feat", " with ", ", ", " & ", " x ", " / ", ";"]
        let cut = separators.compactMap { name.range(of: $0, options: .caseInsensitive)?.lowerBound }.min()
        guard let cut else { return nil }
        let primary = String(name[..<cut]).trimmingCharacters(in: .whitespaces)
        return primary.isEmpty ? nil : primary
    }

    /// Your plays of it in VibePod's stats, over the period.
    func localCount(of entity: ListenBrainzEntity, in range: ListenBrainzRange = .allTime) -> Int {
        let stats = ListeningStatsService.shared
        let entries = range == .allTime ? stats.allEntries() : stats.entries(in: range.local)
        let nameKey = HistoryText.key(entity.name)
        let artistKey = HistoryText.key(entity.artist)
        var keys: [String: String] = [:]
        func key(_ text: String) -> String {
            if let known = keys[text] { return known }
            let made = HistoryText.key(text)
            keys[text] = made
            return made
        }
        switch entity.kind {
        case .artist:
            return entries.reduce(0) { $0 + (key(stats.artist(for: $1)) == nameKey ? 1 : 0) }
        case .album:
            return entries.reduce(0) { count, entry in
                count + (key(entry.album) == nameKey && (artistKey.isEmpty || key(stats.artist(for: entry)) == artistKey || key(entry.artist) == artistKey) ? 1 : 0)
            }
        case .song:
            if let id = entity.songID {
                return entries.reduce(0) { $0 + ($1.songID == id ? 1 : 0) }
            }
            return entries.reduce(0) { count, entry in
                count + (key(entry.title) == nameKey && (key(entry.artist) == artistKey || key(stats.artist(for: entry)) == artistKey) ? 1 : 0)
            }
        }
    }

    // MARK: Keychain

    private enum Keychain {
        private static let service = "com.fares.lrc.player.listenbrainz"
        private static let account = "token"

        private static var query: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account
            ]
        }

        static func read() -> String? {
            var request = query
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }

        static func write(_ value: String) {
            delete()
            var item = query
            item[kSecValueData as String] = Data(value.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }

        static func delete() {
            SecItemDelete(query as CFDictionary)
        }
    }
}

// MARK: - Countries

/// ListenBrainz names countries in ISO alpha-3; flags and names need alpha-2.
enum CountryCodes {
    private static let table: [String: String] = {
        let pairs = "ABWAW AFGAF AGOAO AIAAI ALAAX ALBAL ANDAD AREAE ARGAR ARMAM ASMAS ATAAQ ATFTF ATGAG AUSAU AUTAT AZEAZ BDIBI BELBE BENBJ BESBQ BFABF BGDBD BGRBG BHRBH BHSBS BIHBA BLMBL BLRBY BLZBZ BMUBM BOLBO BRABR BRBBB BRNBN BTNBT BVTBV BWABW CAFCF CANCA CCKCC CHECH CHLCL CHNCN CIVCI CMRCM CODCD COGCG COKCK COLCO COMKM CPVCV CRICR CUBCU CUWCW CXRCX CYMKY CYPCY CZECZ DEUDE DJIDJ DMADM DNKDK DOMDO DZADZ ECUEC EGYEG ERIER ESHEH ESPES ESTEE ETHET FINFI FJIFJ FLKFK FRAFR FROFO FSMFM GABGA GBRGB GEOGE GGYGG GHAGH GIBGI GINGN GLPGP GMBGM GNBGW GNQGQ GRCGR GRDGD GRLGL GTMGT GUFGF GUMGU GUYGY HKGHK HMDHM HNDHN HRVHR HTIHT HUNHU IDNID IMNIM INDIN IOTIO IRLIE IRNIR IRQIQ ISLIS ISRIL ITAIT JAMJM JEYJE JORJO JPNJP KAZKZ KENKE KGZKG KHMKH KIRKI KNAKN KORKR KWTKW LAOLA LBNLB LBRLR LBYLY LCALC LIELI LKALK LSOLS LTULT LUXLU LVALV MACMO MAFMF MARMA MCOMC MDAMD MDGMG MDVMV MEXMX MHLMH MKDMK MLIML MLTMT MMRMM MNEME MNGMN MNPMP MOZMZ MRTMR MSRMS MTQMQ MUSMU MWIMW MYSMY MYTYT NAMNA NCLNC NERNE NFKNF NGANG NICNI NIUNU NLDNL NORNO NPLNP NRUNR NZLNZ OMNOM PAKPK PANPA PCNPN PERPE PHLPH PLWPW PNGPG POLPL PRIPR PRKKP PRTPT PRYPY PSEPS PYFPF QATQA REURE ROURO RUSRU RWARW SAUSA SDNSD SENSN SGPSG SGSGS SHNSH SJMSJ SLBSB SLESL SLVSV SMRSM SOMSO SPMPM SRBRS SSDSS STPST SURSR SVKSK SVNSI SWESE SWZSZ SXMSX SYCSC SYRSY TCATC TCDTD TGOTG THATH TJKTJ TKLTK TKMTM TLSTL TONTO TTOTT TUNTN TURTR TUVTV TWNTW TZATZ UGAUG UKRUA UMIUM URYUY USAUS UZBUZ VATVA VCTVC VENVE VGBVG VIRVI VNMVN VUTVU WLFWF WSMWS XKKXK YEMYE ZAFZA ZMBZM ZWEZW"
        var table: [String: String] = [:]
        for pair in pairs.split(separator: " ") where pair.count == 5 {
            table[String(pair.prefix(3))] = String(pair.suffix(2))
        }
        return table
    }()

    static func alpha2(_ alpha3: String) -> String? {
        table[alpha3.uppercased()]
    }
}
