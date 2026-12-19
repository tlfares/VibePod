import AppIntents
import Foundation
import UIKit

// MARK: - Snapshot

/// An album or a playlist as the Quick Play widget draws it. The app writes
/// these, with a small copy of each cover beside them.
struct QuickPlayItem: Codable, Hashable, Identifiable {
    enum Kind: String, Codable {
        case album, playlist
    }

    /// "album:artist|||name|single" or "playlist:UUID": what the app plays.
    let id: String
    let kind: Kind
    let title: String
    /// The artist, or "Playlist".
    let subtitle: String
    /// The cover's file in the widget's folder; nil without one.
    let artwork: String?

    var placeholderSymbol: String { kind == .playlist ? "music.note.list" : "music.note" }
}

struct QuickPlaySnapshot: Codable, Equatable {
    /// Home's suggestions, albums and playlists only.
    var suggestions: [QuickPlayItem] = []
    /// Home's Pinned shelf, in its order.
    var pinned: [QuickPlayItem] = []
    /// Every playlist with songs: the ones a widget can be given.
    var playlists: [QuickPlayItem] = []
    /// Home's Recently Played shelf, the latest first.
    var recent: [QuickPlayItem] = []
    /// Home's Recently Added shelf, the latest first.
    var added: [QuickPlayItem] = []
    /// The album or playlist the queue was started from.
    var playingID: String?

    init(suggestions: [QuickPlayItem] = [], pinned: [QuickPlayItem] = [], playlists: [QuickPlayItem] = [],
         recent: [QuickPlayItem] = [], added: [QuickPlayItem] = [], playingID: String? = nil) {
        self.suggestions = suggestions
        self.pinned = pinned
        self.playlists = playlists
        self.recent = recent
        self.added = added
        self.playingID = playingID
    }

    /// An earlier version's file lacks the newer lists.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        suggestions = try container.decodeIfPresent([QuickPlayItem].self, forKey: .suggestions) ?? []
        pinned = try container.decodeIfPresent([QuickPlayItem].self, forKey: .pinned) ?? []
        playlists = try container.decodeIfPresent([QuickPlayItem].self, forKey: .playlists) ?? []
        recent = try container.decodeIfPresent([QuickPlayItem].self, forKey: .recent) ?? []
        added = try container.decodeIfPresent([QuickPlayItem].self, forKey: .added) ?? []
        playingID = try container.decodeIfPresent(String.self, forKey: .playingID)
    }
}

enum QuickPlayStore {
    private static let fileName = "quick-play.json"

    static var directoryURL: URL? {
        #if targetEnvironment(macCatalyst)
        return nil
        #else
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: WidgetAppGroup.id)?
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("LRCplayerWidget", isDirectory: true)
            .appendingPathComponent("QuickPlay", isDirectory: true)
        #endif
    }

    static func read() -> QuickPlaySnapshot {
        readIfAvailable() ?? QuickPlaySnapshot()
    }

    /// Nil when there's none yet, or it can't be read: before the first
    /// unlock after a restart.
    static func readIfAvailable() -> QuickPlaySnapshot? {
        guard let url = directoryURL?.appendingPathComponent(fileName),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return try? JSONDecoder().decode(QuickPlaySnapshot.self, from: data)
    }

    /// False when nothing changed: the widget needn't reload.
    @discardableResult
    static func write(_ snapshot: QuickPlaySnapshot) -> Bool {
        guard let directoryURL, let data = try? JSONEncoder().encode(snapshot) else { return false }
        let url = directoryURL.appendingPathComponent(fileName)
        guard (try? Data(contentsOf: url)) != data else {
            // An earlier version's file could only be read unlocked.
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                   ofItemAtPath: url.path)
            return false
        }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            // Readable while the phone is locked: the widget redraws then,
            // when a song changes in a pocket.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    static func artworkURL(_ name: String) -> URL? {
        directoryURL?.appendingPathComponent(name, isDirectory: false)
    }

    static func artwork(_ name: String?) -> UIImage? {
        guard let name, let url = artworkURL(name) else { return nil }
        return UIImage(contentsOfFile: url.path)
    }
}

/// Whether the widget shows the player or the albums and playlists: a tap
/// on one turns it into the player, its back button returns.
enum QuickPlayMode {
    private static let key = "quickPlayShowsPlayer"

    static var showsPlayer: Bool {
        get { WidgetAppGroup.defaults?.bool(forKey: key) ?? false }
        set { WidgetAppGroup.defaults?.set(newValue, forKey: key) }
    }
}

/// The album or playlist in the middle of the widget's covers, for each
/// thing a widget can show: its arrows move it, a tap on one sets it.
enum QuickPlayFocus {
    private static func key(_ source: String) -> String { "quickPlayFocus." + source }

    static func itemID(for source: String) -> String? {
        WidgetAppGroup.defaults?.string(forKey: key(source))
    }

    static func set(_ itemID: String, for source: String) {
        WidgetAppGroup.defaults?.set(itemID, forKey: key(source))
    }
}

// MARK: - Intents

/// Plays an album or a playlist from the widget; the one already playing
/// carries on.
struct PlayQuickPlayItemIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Album or Playlist"
    static let isDiscoverable = false

    @Parameter(title: "Item")
    var itemID: String

    /// What the widget shows: back from the player, it shows this one.
    @Parameter(title: "Show")
    var source: String?

    init() {}

    init(itemID: String, source: String) {
        self.itemID = itemID
        self.source = source
    }

    func perform() async throws -> some IntentResult {
        if let source { QuickPlayFocus.set(itemID, for: source) }
        await runPlay()
        return .result()
    }
}

/// The widget's arrows and side covers: brings an album or a playlist to
/// the middle.
struct FocusQuickPlayItemIntent: AppIntent {
    static let title: LocalizedStringResource = "Show Album or Playlist"
    static let isDiscoverable = false

    @Parameter(title: "Item")
    var itemID: String

    @Parameter(title: "Show")
    var source: String

    init() {}

    init(itemID: String, source: String) {
        self.itemID = itemID
        self.source = source
    }

    func perform() async throws -> some IntentResult {
        QuickPlayFocus.set(itemID, for: source)
        return .result()
    }
}

/// The player's back button: the widget shows its albums and playlists
/// again, the music playing on.
struct ShowQuickPlayChoicesIntent: AppIntent {
    static let title: LocalizedStringResource = "Back to Albums and Playlists"
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        QuickPlayMode.showsPlayer = false
        return .result()
    }
}
