#if DEBUG
import Foundation

/// Runs whole conversations through the assistant and writes down what it
/// said and did, for checking it against the real on-device model from the
/// Mac: launch the simulator's app with ASSISTANT_BENCH set to a JSON file
/// ([[String]], one array per conversation); the results go next to it.
@MainActor
enum AssistantBench {
    private static let path = ProcessInfo.processInfo.environment["ASSISTANT_BENCH"]
    /// Nothing plays and nothing stays while it runs.
    static let isRunning = path != nil

    static func runIfAsked() async {
        guard let path, let data = FileManager.default.contents(atPath: path),
              let conversations = try? JSONDecoder().decode([[String]].self, from: data) else { return }
        let library = AppModel.shared.libraryService
        for _ in 0..<60 where library.songs.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        var log = "\(library.songs.count) songs\n"
        let assistant = AssistantService.shared
        for conversation in conversations {
            assistant.clear()
            let before = Set(library.playlists.map(\.id))
            log += "\n=====\n"
            for question in conversation {
                let start = Date()
                let answer = await assistant.send(question)
                log += "\n> \(question)   (\(String(format: "%.1f", -start.timeIntervalSinceNow)) s)\n\(answer?.text ?? "nil")\n"
                for receipt in answer?.receipts ?? [] {
                    let songs = receipt.songIDs.compactMap { id in library.songs.first { $0.id == id }?.title }.joined(separator: ", ")
                    log += "   [\(receipt.isFailure ? "FAILED " : "")\(receipt.title) | \(receipt.detail) | \(songs)]\n"
                }
                try? log.write(toFile: path + ".log", atomically: true, encoding: .utf8)
            }
            for playlist in library.playlists where !before.contains(playlist.id) { library.deletePlaylist(playlist) }
        }
        log += "\nDONE\n"
        try? log.write(toFile: path + ".log", atomically: true, encoding: .utf8)
    }
}
#endif
