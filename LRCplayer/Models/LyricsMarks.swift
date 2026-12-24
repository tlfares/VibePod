import Foundation

/// Where a song's singing really starts and where its outro begins, set
/// by holding a line: a transcript that wrote "Music" over a long intro
/// starts at the first sung word, and an artist talking after the song is
/// kept out of the games (or hidden, the song ending there).
///
/// The LRC file is never changed: the marks are applied to the lyrics as
/// they load, so removing one gives the lyrics back as they were.
struct LyricsMarks: Codable, Equatable, Sendable {
    struct Mark: Codable, Equatable, Sendable {
        /// The line's time and text in the file, to find it again.
        var lineTime: TimeInterval
        var lineText: String
        /// The marked word's index in the line.
        var word: Int
    }

    var start: Mark?
    var outro: Mark?
    /// The outro hidden, and the next song played when it's reached.
    var skipsOutro = false

    var isEmpty: Bool { start == nil && outro == nil }

    // MARK: Store

    static let didChangeNotification = Notification.Name("LyricsMarksDidChange")

    private static var folder: URL {
        LibraryService.dataDirectory.appendingPathComponent("LyricsMarks", isDirectory: true)
    }

    private static func url(for songID: UUID) -> URL {
        folder.appendingPathComponent("\(songID.uuidString).json")
    }

    static func load(for songID: UUID) -> LyricsMarks {
        guard let data = try? Data(contentsOf: url(for: songID)),
              let marks = try? JSONDecoder().decode(LyricsMarks.self, from: data) else { return LyricsMarks() }
        return marks
    }

    static func save(_ marks: LyricsMarks, for songID: UUID) {
        if marks.isEmpty {
            // The last mark removed by hand: said so to the other devices
            // (iCloud Sync never takes a missing file for a deletion, and
            // would bring the marks back).
            if (try? FileManager.default.removeItem(at: url(for: songID))) != nil {
                setRemoved(true, for: songID)
            }
        } else {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? JSONEncoder().encode(marks).write(to: url(for: songID), options: .atomic)
            setRemoved(false, for: songID)
        }
        NotificationCenter.default.post(name: didChangeNotification, object: songID)
    }

    /// New lyrics (or none): marks made on the old ones would cut the new
    /// ones wherever the same words came back.
    static func clear(for songID: UUID) {
        guard FileManager.default.fileExists(atPath: url(for: songID).path) else { return }
        save(LyricsMarks(), for: songID)
    }

    /// A marked line corrected by hand: the mark follows its new text.
    static func lineCorrected(_ line: LyricsLine, to text: String, in lyrics: LRCLyrics, for songID: UUID) {
        var marks = load(for: songID)
        guard !marks.isEmpty else { return }
        let before = marks
        let count = LyricWords.ranges(in: text).count
        for keyPath in [\LyricsMarks.start, \LyricsMarks.outro] {
            guard var mark = marks[keyPath: keyPath], let index = marks.lineIndex(of: mark, in: lyrics),
                  lyrics.lines[index].id == line.id else { continue }
            mark.lineText = text
            mark.word = min(mark.word, max(count - 1, 0))
            marks[keyPath: keyPath] = mark
        }
        if marks != before { save(marks, for: songID) }
    }

    /// Lines cut or joined by hand: a mark stays on its word.
    static func linesBroken(from old: LRCLyrics, into rows: [LyricsLineBreak.Row], new: LRCLyrics, for songID: UUID) {
        var marks = load(for: songID)
        guard !marks.isEmpty else { return }
        let before = marks
        for keyPath in [\LyricsMarks.start, \LyricsMarks.outro] {
            guard let mark = marks[keyPath: keyPath], let line = before.lineIndex(of: mark, in: old) else { continue }
            let count = LyricWords.ranges(in: old.lines[line].text).count
            let word = LyricsLineBreak.Word(line: line, word: min(max(mark.word, 0), max(count - 1, 0)))
            guard let row = rows.firstIndex(where: { $0.words.contains(word) }), new.lines.indices.contains(row),
                  let position = rows[row].words.firstIndex(of: word) else { continue }
            marks[keyPath: keyPath] = Mark(lineTime: new.lines[row].time, lineText: new.lines[row].text, word: position)
        }
        if marks != before { save(marks, for: songID) }
    }

    /// The stored file as is, for iCloud Sync.
    static func rawData(for songID: UUID) -> Data? {
        try? Data(contentsOf: url(for: songID))
    }

    /// Another device's file. Marks with nothing in them were removed by
    /// hand there: the same here.
    static func setRawData(_ data: Data, for songID: UUID) {
        if let marks = try? JSONDecoder().decode(LyricsMarks.self, from: data), marks.isEmpty {
            setRemoved(true, for: songID)
            guard (try? FileManager.default.removeItem(at: url(for: songID))) != nil else { return }
        } else {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard (try? data.write(to: url(for: songID), options: .atomic)) != nil else { return }
            setRemoved(false, for: songID)
        }
        NotificationCenter.default.post(name: didChangeNotification, object: songID)
    }

    // MARK: Removed

    private static let removedKey = "lyricsMarksRemovedByHand"

    /// The marks removed by hand (what iCloud Sync carries is marks with
    /// nothing in them).
    static func isRemoved(for songID: UUID) -> Bool {
        UserDefaults.standard.stringArray(forKey: removedKey)?.contains(songID.uuidString) == true
    }

    private static func setRemoved(_ removed: Bool, for songID: UUID) {
        guard isRemoved(for: songID) != removed else { return }
        var songs = Set(UserDefaults.standard.stringArray(forKey: removedKey) ?? [])
        if removed { songs.insert(songID.uuidString) } else { songs.remove(songID.uuidString) }
        UserDefaults.standard.set(songs.sorted(), forKey: removedKey)
    }

    // MARK: Applying

    /// The lyrics as shown and played: before the start and (when skipped)
    /// the outro left out, the marked lines split at their word.
    struct Applied: Sendable {
        var lyrics: LRCLyrics
        var timings: [LyricsLine.ID: [WordTiming]]
        /// Shown line → the file's line it comes from.
        var rawLines: [LyricsLine.ID: LyricsLine.ID]
        /// The outro's lines (kept out of the games).
        var outroLines: Set<LyricsLine.ID>
        /// When the outro starts, on the lyrics' clock.
        var outroTime: TimeInterval?
        var skipsOutro: Bool
    }

    /// The index of the file's line a mark points to.
    func lineIndex(of mark: Mark, in lyrics: LRCLyrics) -> Int? {
        let lines = lyrics.lines
        if let exact = lines.firstIndex(where: { abs($0.time - mark.lineTime) < 0.02 && $0.text == mark.lineText }) {
            return exact
        }
        // The line corrected or moved a little: the same text nearest, or
        // the line at the same time.
        let sameText = lines.indices.filter { lines[$0].text == mark.lineText }
        if let nearest = sameText.min(by: { abs(lines[$0].time - mark.lineTime) < abs(lines[$1].time - mark.lineTime) }) {
            return nearest
        }
        return lines.firstIndex { abs($0.time - mark.lineTime) < 0.02 && !$0.isInstrumentalGap }
    }

    func apply(to lyrics: LRCLyrics, timings: [LyricsLine.ID: [WordTiming]], forGames: Bool = false) -> Applied {
        var applied = Applied(lyrics: lyrics, timings: timings, rawLines: [:], outroLines: [], outroTime: nil, skipsOutro: skipsOutro)
        for line in lyrics.lines { applied.rawLines[line.id] = line.id }
        guard !isEmpty, lyrics.hasTimedLyrics else { return applied }

        struct Row {
            var line: LyricsLine
            var timings: [WordTiming]?
            var raw: LyricsLine.ID
            var isOutro = false
        }
        var rows = lyrics.lines.map { Row(line: $0, timings: timings[$0.id], raw: $0.id) }
        let startIndex = start.flatMap { lineIndex(of: $0, in: lyrics) }
        var outroIndex = outro.flatMap { lineIndex(of: $0, in: lyrics) }
        if let startIndex, let index = outroIndex, index < startIndex { outroIndex = nil }

        // The outro first (it may split a line the start also cuts).
        if let index = outroIndex, let mark = outro {
            let row = rows[index]
            let ranges = LyricWords.ranges(in: row.line.text)
            let word = min(max(mark.word, 0), max(ranges.count - 1, 0))
            if word > 0, word < ranges.count {
                let head = String(row.line.text[..<ranges[word].lowerBound]).trimmingCharacters(in: .whitespaces)
                let tail = String(row.line.text[ranges[word].lowerBound...])
                let next = index + 1 < rows.count ? rows[index + 1].line.time : row.line.time + 4
                let splitTime = row.timings.flatMap { $0.indices.contains(word) ? $0[word].start : nil }
                    ?? row.line.time + (next - row.line.time) * Double(word) / Double(ranges.count)
                let first = Row(line: LyricsLine(time: row.line.time, text: head), timings: row.timings.map { Array($0.prefix(word)) }, raw: row.raw)
                let second = Row(line: LyricsLine(time: splitTime, text: tail), timings: row.timings.map { Array($0.dropFirst(word)) }, raw: row.raw, isOutro: true)
                rows.replaceSubrange(index...index, with: [first, second])
                outroIndex = index + 1
            }
            if let index = outroIndex {
                for i in index..<rows.count { rows[i].isOutro = true }
                applied.outroTime = rows[index].line.time
            }
        }

        if let index = startIndex, let mark = start {
            let row = rows[index]
            let ranges = LyricWords.ranges(in: row.line.text)
            let word = min(max(mark.word, 0), max(ranges.count - 1, 0))
            var line = row.line
            var lineTimings = row.timings
            if word > 0, word < ranges.count {
                let text = String(row.line.text[ranges[word].lowerBound...])
                let time = row.timings.flatMap { $0.indices.contains(word) ? $0[word].start : nil } ?? row.line.time
                line = LyricsLine(time: time, text: text)
                lineTimings = row.timings.map { Array($0.dropFirst(word)) }
            }
            rows.replaceSubrange(0...index, with: [Row(line: line, timings: lineTimings, raw: row.raw, isOutro: row.isOutro)])
        }

        // Hidden outro: an empty line ends the last sung one there.
        if skipsOutro || forGames, let first = rows.firstIndex(where: \.isOutro) {
            let time = rows[first].line.time
            rows.removeSubrange(first...)
            if !forGames { rows.append(Row(line: LyricsLine(time: time, text: ""), timings: nil, raw: rows.last?.raw ?? UUID())) }
        }

        var result = lyrics
        result.lines = rows.map(\.line)
        applied.lyrics = result
        applied.timings = [:]
        applied.rawLines = [:]
        applied.outroLines = []
        for row in rows {
            if let timings = row.timings, !timings.isEmpty { applied.timings[row.line.id] = timings }
            applied.rawLines[row.line.id] = row.raw
            if row.isOutro { applied.outroLines.insert(row.line.id) }
        }
        return applied
    }

    /// The lyrics a game asks about: from the real start, the outro left out.
    static func forGames(_ lyrics: LRCLyrics, songID: UUID) -> (lyrics: LRCLyrics, timings: [LyricsLine.ID: [WordTiming]]) {
        let timings = WordSyncStore.load(for: songID, lyrics: lyrics)
        let marks = load(for: songID)
        guard !marks.isEmpty else { return (lyrics, timings) }
        let applied = marks.apply(to: lyrics, timings: timings, forGames: true)
        return (applied.lyrics, applied.timings)
    }
}
