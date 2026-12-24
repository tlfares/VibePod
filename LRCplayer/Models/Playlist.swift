import Foundation
import os

enum PlaylistSortOrder: String, Codable, CaseIterable {
    case manual
    case title
    case artist
    case dateAdded

    var title: String {
        switch self {
        case .manual: String(localized: "Manual")
        case .title: String(localized: "Title")
        case .artist: String(localized: "Artist")
        case .dateAdded: String(localized: "Date Added")
        }
    }

    var systemImage: String {
        switch self {
        case .manual: "arrow.up.arrow.down"
        case .title: "textformat"
        case .artist: "person"
        case .dateAdded: "calendar"
        }
    }
}

struct ImportedPlaylistMatch: Codable, Equatable {
    var remoteID: String
    var localSongID: UUID?
    var isRemoved: Bool
}

struct ImportSource: Codable, Equatable {
    var service: String
    var playlistID: String
    var url: String
    var matches: [ImportedPlaylistMatch]
}

enum PlaylistCover: Codable, Hashable, Sendable {
    /// 2x2 mix of the first four albums, even when there's imported artwork.
    case mosaic
    /// A cover drawn by the app with the playlist's name.
    case generated(CoverPalette)
    /// A generated cover in one of the newer styles.
    case styled(CoverPalette, CoverStyle)
}

struct Playlist: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var description: String
    var songs: [UUID]
    var createdAt: Date
    var modifiedAt: Date
    var artworkData: Data?
    var isSmartPlaylist: Bool
    var sortOrder: PlaylistSortOrder
    var manualSongOrder: [UUID]?
    var importSource: ImportSource?
    /// Set on Autolists: the app picks the songs from these rules.
    var autolist: AutolistRules?
    /// When the Autolist's songs were last picked; it waits for its
    /// `refresh` interval from there.
    var autolistUpdatedAt: Date?
    /// The cover the user picked; `nil`: the imported artwork if there is one,
    /// else the mosaic.
    var cover: PlaylistCover?
    /// Set on the Labo's Mashups playlist: it keeps every mashup of the
    /// library, in the order the user picks, and nothing else.
    var mashupsOnly: Bool?
    /// The same for its Remixes playlist.
    var remixesOnly: Bool?

    init(
        id: UUID = UUID(),
        name: String,
        description: String = "",
        songs: [UUID] = [],
        createdAt: Date = Date(),
        modifiedAt: Date = Date(),
        artworkData: Data? = nil,
        isSmartPlaylist: Bool = false,
        sortOrder: PlaylistSortOrder = .manual,
        manualSongOrder: [UUID]? = nil,
        importSource: ImportSource? = nil,
        autolist: AutolistRules? = nil,
        cover: PlaylistCover? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.songs = songs
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.artworkData = artworkData
        self.isSmartPlaylist = isSmartPlaylist
        self.sortOrder = sortOrder
        self.manualSongOrder = manualSongOrder
        self.importSource = importSource
        self.autolist = autolist
        self.cover = cover
    }

    var isAutolist: Bool { autolist != nil }
    /// Set on the playlists the Lab fills by itself.
    var lab: LabPlaylist? { LabPlaylist.allCases.first { self[keyPath: $0.flag] == true || id == $0.localID } }

    /// Songs can be added by hand (Autolists, Mashups and Remixes fill themselves).
    var takesSongs: Bool { !isAutolist && lab == nil }

    /// The generated cover in a given palette (playlists use their name).
    func generatedCover(_ palette: CoverPalette, style: CoverStyle = .classic) -> GeneratedCover {
        GeneratedCover(number: nil, title: name, caption: "", symbol: "music.note.list", palette: palette, style: style)
    }

    /// The palette of the cover on screen, when the app draws it.
    var coverPalette: CoverPalette? {
        if let autolist { return autolist.resolvedPalette }
        if case let .generated(palette) = cover { return palette }
        if case let .styled(palette, _) = cover { return palette }
        return nil
    }

    var songCount: Int { songs.count }

    var formattedDuration: String {
        String(localized: "\(songCount) songs")
    }

    static func == (lhs: Playlist, rhs: Playlist) -> Bool {
        lhs.id == rhs.id && lhs.songs == rhs.songs && lhs.name == rhs.name && lhs.artworkData == rhs.artworkData && lhs.sortOrder == rhs.sortOrder && lhs.importSource == rhs.importSource && lhs.autolist == rhs.autolist && lhs.cover == rhs.cover && lhs.mashupsOnly == rhs.mashupsOnly && lhs.remixesOnly == rhs.remixesOnly
    }
}

// MARK: - The Lab's own

/// The playlists that keep all that's made in the Lab, each its kind and
/// nothing else, in the order the user picks.
enum LabPlaylist: String, CaseIterable, Sendable {
    case mashups, remixes

    /// The playlist's name, and its songs' album.
    var name: String {
        switch self {
        case .mashups: "Mashups"
        case .remixes: "Remixes"
        }
    }

    var symbol: String {
        switch self {
        case .mashups: "waveform.and.mic"
        case .remixes: "slider.vertical.3"
        }
    }

    func keeps(_ song: Song) -> Bool {
        switch self {
        case .mashups: song.mashup != nil
        case .remixes: song.remix != nil
        }
    }

    var flag: WritableKeyPath<Playlist, Bool?> {
        switch self {
        case .mashups: \.mashupsOnly
        case .remixes: \.remixesOnly
        }
    }

    /// This device's. Known here as well as by its flag: an older VibePod on
    /// another device drops the flag when it syncs the playlist back.
    var localID: UUID? {
        get { Self.localIDs.withLock { $0[self] } }
        nonmutating set {
            Self.localIDs.withLock { $0[self] = newValue }
            UserDefaults.standard.set(newValue?.uuidString, forKey: localIDKey)
        }
    }
    private var localIDKey: String { "\(rawValue)PlaylistLocalID" }
    private static let localIDs = OSAllocatedUnfairLock<[LabPlaylist: UUID]>(
        initialState: Dictionary(uniqueKeysWithValues: allCases.compactMap { kind in
            UserDefaults.standard.string(forKey: kind.localIDKey).flatMap(UUID.init(uuidString:)).map { (kind, $0) }
        })
    )

    /// Once deleted it stays so, until it's made again from the Autolist editor.
    var isDeleted: Bool {
        get { UserDefaults.standard.bool(forKey: "\(rawValue)PlaylistDeleted") }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: "\(rawValue)PlaylistDeleted") }
    }
}

// MARK: - Why each song is there

/// The lines that put each song in a playlist the Assistant made on a
/// subject, shown under the songs until the user hides them. Kept on this
/// device.
@MainActor
enum PlaylistReasons {
    struct Entry: Codable {
        var lines: [UUID: String]
        var hidden = false
    }

    static let didChange = Notification.Name("PlaylistReasonsDidChange")
    private static let url = URL.applicationSupportDirectory.appending(path: "PlaylistReasons.json")
    private static var entries: [UUID: Entry] = {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([UUID: Entry].self, from: data)) ?? [:]
    }()

    static func set(_ lines: [UUID: String], for playlist: UUID) {
        entries[playlist] = lines.isEmpty ? nil : Entry(lines: lines)
        save()
    }

    static func has(_ playlist: UUID) -> Bool { entries[playlist] != nil }
    static func isShown(_ playlist: UUID) -> Bool { entries[playlist].map { !$0.hidden } ?? false }

    static func setShown(_ shown: Bool, for playlist: UUID) {
        guard entries[playlist] != nil else { return }
        entries[playlist]?.hidden = !shown
        save()
    }

    /// The line shown under a song, if they're shown.
    static func line(for song: UUID, in playlist: UUID?) -> String? {
        guard let playlist, let entry = entries[playlist], !entry.hidden else { return nil }
        return entry.lines[song]
    }

    private static func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
