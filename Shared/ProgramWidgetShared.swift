import AppIntents
import Foundation
import SwiftUI

// MARK: - Snapshot

/// A Program as the widget draws it. The app writes these: it alone knows
/// the library behind each Program's summary.
struct WidgetProgram: Codable, Hashable, Identifiable {
    enum State: String, Codable {
        case idle, playing, paused
    }

    let id: UUID
    let name: String
    let symbol: String
    /// The palette's two colors, 0–255 RGB.
    let start: [Double]
    let end: [Double]
    /// Under its name: what it plays ("Library, Shuffled"), or its
    /// description off, how many actions and how long ("2 actions · 45 min").
    let summary: String
    /// How long before its sleep timer stops it ("30 min").
    var stopAfterText: String?
    var state: State = .idle
    /// "Step 2 of 4" while it plays, "Paused · Step 2 of 4" set aside.
    var statusText: String?
    /// While it plays, when its sleep timer stops it.
    var stopsAt: Date?

    var gradient: LinearGradient {
        LinearGradient(colors: [Self.color(start), Self.color(end)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var endColor: Color { Self.color(end) }

    private static func color(_ rgb: [Double]) -> Color {
        guard rgb.count == 3 else { return .gray }
        return Color(red: rgb[0] / 255, green: rgb[1] / 255, blue: rgb[2] / 255)
    }

    var entity: ProgramEntity { ProgramEntity(id: id, name: name, symbol: symbol) }
}

/// How the medium and large widgets show their Programs, set in Settings:
/// the Playlists page's rows, or tiles two by two.
enum ProgramsWidgetLayout: String, CaseIterable, Identifiable {
    case list, grid

    static let storageKey = "widgetProgramsLayout"

    var id: String { rawValue }

    static var current: ProgramsWidgetLayout {
        WidgetAppGroup.defaults?.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .list
    }
}

enum WidgetProgramsStore {
    private static let key = "widgetProgramsSnapshot"

    static func read() -> [WidgetProgram] {
        guard let data = WidgetAppGroup.defaults?.data(forKey: key),
              let programs = try? JSONDecoder().decode([WidgetProgram].self, from: data) else { return [] }
        return programs
    }

    /// False when nothing changed: the widget needn't reload.
    @discardableResult
    static func write(_ programs: [WidgetProgram]) -> Bool {
        guard let defaults = WidgetAppGroup.defaults,
              let data = try? JSONEncoder().encode(programs) else { return false }
        guard defaults.data(forKey: key) != data else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}

// MARK: - Entity

/// A Program, for Shortcuts and for picking the one a widget shows.
struct ProgramEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Program")
    static let defaultQuery = ProgramEntityQuery()

    let id: UUID
    let name: String
    let symbol: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: symbol))
    }
}

/// The app reads its Programs, the widget the app's last snapshot: each
/// target has its own `allPrograms()`.
struct ProgramEntityQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [ProgramEntity] {
        let programs = await allPrograms()
        return identifiers.compactMap { id in programs.first { $0.id == id } }
    }

    func entities(matching string: String) async throws -> [ProgramEntity] {
        let key = string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return await allPrograms().filter {
            $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).contains(key)
        }
    }

    func suggestedEntities() async throws -> [ProgramEntity] {
        await allPrograms()
    }

    func defaultResult() async -> ProgramEntity? {
        await allPrograms().first
    }
}

// MARK: - Intents

/// Plays a Program, or takes it up where it was paused, like its tile.
struct PlayProgramIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play Program"
    static let description = IntentDescription("Plays one of your programs, or resumes it where it was paused.")

    @Parameter(title: "Program")
    var program: ProgramEntity

    init() {}

    init(program: ProgramEntity) {
        self.program = program
    }

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$program)")
    }

    func perform() async throws -> some IntentResult {
        try await runPlay()
        return .result()
    }
}

/// Sets the playing Program aside, to be resumed later.
struct PauseProgramIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Pause Program"
    static let description = IntentDescription("Pauses the program playing, to resume it later where it stopped.")
    static let isDiscoverable = false

    init() {}

    func perform() async throws -> some IntentResult {
        await runPause()
        return .result()
    }
}

/// Playing, the music stops; paused, its progress goes.
struct StopProgramIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Stop Program"
    static let description = IntentDescription("Stops a program and forgets where it was.")
    static let isDiscoverable = false

    @Parameter(title: "Program")
    var program: ProgramEntity

    init() {}

    init(program: ProgramEntity) {
        self.program = program
    }

    func perform() async throws -> some IntentResult {
        await runStop()
        return .result()
    }
}

// MARK: - Links

/// What a tap on the widget opens: a Program's editor, as its tile does in
/// the app, or a new one.
enum ProgramWidgetLink {
    static func edit(_ id: UUID) -> URL {
        URL(string: "lrcplayer://program?id=\(id.uuidString)")!
    }

    static let new = URL(string: "lrcplayer://program?new=1")!
}
