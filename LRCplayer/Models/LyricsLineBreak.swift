import Foundation
import NaturalLanguage

/// Where one lyric line ends and the next begins, fixed by hand: a line cut
/// in two, or its last (first) words given to the line after (before) it.
/// A transcript often breaks them in the wrong place.
enum LyricsLineBreak: Equatable, Sendable {
    /// The line cut before this word.
    case split(at: Int)
    /// This word and those after it start the next line (all: one line).
    case toNext(from: Int)
    /// This word and those before it end the previous line (all: one line).
    case toPrevious(through: Int)

    /// A line of the lyrics once edited.
    struct Row: Equatable, Sendable {
        var time: TimeInterval
        var text: String
        /// Empty: this line has no word timings.
        var timings: [WordTiming]
        /// The line it was, for what is kept per line.
        var line: Int
        /// The words it is made of, as they were: line and word.
        var words: [Word]
    }

    struct Word: Hashable, Sendable {
        var line: Int
        var word: Int
    }

    /// The sung line before (after) this one, past an instrumental gap.
    static func neighbour(of index: Int, by step: Int, in lines: [LyricsLine]) -> Int? {
        var other = index + step
        while lines.indices.contains(other) {
            if !lines[other].isInstrumentalGap { return other }
            other += step
        }
        return nil
    }

    /// The lyrics' lines with this edit made to one of them; nil when it
    /// can't be, or changes nothing.
    func apply(to index: Int, in lines: [LyricsLine], timings: [LyricsLine.ID: [WordTiming]]) -> [Row]? {
        guard lines.indices.contains(index) else { return nil }
        var rows = lines.indices.map { i in
            let count = LyricWords.ranges(in: lines[i].text).count
            let own = timings[lines[i].id] ?? []
            return Row(time: lines[i].time, text: lines[i].text, timings: own.count == count ? own : [], line: i,
                       words: (0..<count).map { Word(line: i, word: $0) })
        }
        let row = rows[index]
        let count = row.words.count
        let following = lines.indices.contains(index + 1) ? lines[index + 1].time : nil

        switch self {
        case let .split(word):
            guard word > 0, word < count else { return nil }
            var (first, second) = Self.cut(row, at: word, before: following)
            second.text = Self.capitalized(second.text, like: row.text)
            first.line = index
            rows.replaceSubrange(index...index, with: [first, second])

        case let .toNext(word):
            guard word >= 0, word < count, let next = Self.neighbour(of: index, by: 1, in: lines) else { return nil }
            let (kept, moved) = word == 0 ? (nil, row) : { ($0.0, $0.1) }(Self.cut(row, at: word, before: following)) as (Row?, Row)
            var joined = Self.joined(moved, rows[next], in: lines)
            joined.time = min(moved.time, rows[next].time)
            joined.line = next
            if kept != nil { joined.text = Self.capitalized(joined.text, like: rows[next].text) }
            // A gap between the two would now fall inside the line.
            rows.replaceSubrange(index...next, with: [kept, joined].compactMap { $0 })

        case let .toPrevious(word):
            guard word >= 0, word < count, let previous = Self.neighbour(of: index, by: -1, in: lines) else { return nil }
            var kept: Row?
            var moved = row
            if word < count - 1 {
                let parts = Self.cut(row, at: word + 1, before: following)
                moved = parts.0
                kept = parts.1
                kept?.text = Self.capitalized(parts.1.text, like: row.text)
            }
            var joined = Self.joined(rows[previous], moved, in: lines)
            joined.line = previous
            rows.replaceSubrange(previous...index, with: [joined, kept].compactMap { $0 })
        }
        return rows
    }

    /// Cut before a word, the second part timed where that word is sung (or
    /// about there, without word timings).
    private static func cut(_ row: Row, at word: Int, before following: TimeInterval?) -> (Row, Row) {
        let ranges = LyricWords.ranges(in: row.text)
        let start = ranges[word].lowerBound
        let head = String(row.text[..<start]).trimmingCharacters(in: .whitespaces)
        let tail = String(row.text[start...]).trimmingCharacters(in: .whitespaces)
        let time: TimeInterval
        if row.timings.indices.contains(word) {
            time = row.timings[word].start
        } else {
            // Sung evenly until the next line, a long break after it not
            // counted.
            let length = Double(row.text.count)
            let span = min((following ?? .infinity) - row.time, length * 0.12 + 1)
            time = row.time + max(span, 0) * Double(row.text.distance(from: row.text.startIndex, to: start)) / max(length, 1)
        }
        // Lines stay in order whatever the timings say.
        var clamped = max(time, row.time + 0.01)
        if let following, following > row.time + 0.02 { clamped = min(clamped, following - 0.01) }
        let first = Row(time: row.time, text: head, timings: Array(row.timings.prefix(word)), line: row.line, words: Array(row.words.prefix(word)))
        let second = Row(time: clamped, text: tail, timings: Array(row.timings.dropFirst(word)), line: row.line, words: Array(row.words.dropFirst(word)))
        return (first, second)
    }

    private static func joined(_ first: Row, _ second: Row, in lines: [LyricsLine]) -> Row {
        let timed = !first.timings.isEmpty && !second.timings.isEmpty
        return Row(time: first.time, text: first.text + " " + midLine(second.text, in: lines),
                   timings: timed ? first.timings + second.timings : [], line: first.line, words: first.words + second.words)
    }

    /// A line's first word, now inside a line, loses the capital it had for
    /// being first: a name, or "I", keeps it.
    private static func midLine(_ text: String, in lines: [LyricsLine]) -> String {
        guard let range = LyricWords.ranges(in: text).first else { return text }
        let word = String(text[range])
        let small = word.prefix(1).lowercased() + word.dropFirst()
        guard small != word else { return text }
        let bare = small.trimmingCharacters(in: .punctuationCharacters)
        let isCommon = littleWords.contains(bare) || isPlainWord(range, in: text) || lines.contains { line in
            LyricWords.ranges(in: line.text).contains { line.text[$0].trimmingCharacters(in: .punctuationCharacters) == bare }
        }
        return isCommon ? text.replacingCharacters(in: range, with: small) : text
    }

    /// A verb, a pronoun, an adverb…: what can't be a name.
    private static func isPlainWord(_ range: Range<String.Index>, in text: String) -> Bool {
        // "I", "I'm", "OK": written so anywhere.
        let letters = text[range].prefix { $0.isLetter }
        guard letters.count > 1, letters.dropFirst().allSatisfy(\.isLowercase) else { return false }
        // Read small: with its capital, any first word looks like a name.
        let read = text.replacingCharacters(in: range, with: text[range].lowercased())
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = read
        let plain: Set<NLTag> = [.verb, .pronoun, .determiner, .adverb, .preposition, .conjunction, .particle, .interjection, .number]
        return tagger.tag(at: read.startIndex, unit: .word, scheme: .lexicalClass).0.map(plain.contains) ?? false
    }

    /// Never names, in English and French.
    private static let littleWords: Set<String> = [
        "like", "then", "now", "here", "there", "what", "where", "why", "how", "who", "never", "always", "because", "until", "while", "oh", "yeah", "no", "yes",
        "puis", "alors", "où", "comment", "pourquoi", "jamais", "toujours", "parce", "oui", "non",
        "the", "a", "an", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "from", "with", "that", "this", "is", "it",
        "you", "we", "he", "she", "they", "my", "your", "our", "his", "her", "their", "if", "when", "as", "be", "not", "just", "all", "us", "nobody", "somebody", "everybody", "nothing", "everything",
        "et", "ou", "mais", "à", "tout", "rien", "le", "la", "les", "un", "une", "des", "de", "du", "que", "qui", "quand", "si", "dans", "pour", "sur",
        "avec", "sans", "par", "en", "au", "aux", "ce", "cette", "je", "tu", "il", "elle", "on", "nous", "vous", "ils", "elles",
        "mon", "ma", "mes", "ton", "ta", "tes", "son", "sa", "ses", "pas", "comme", "c’est", "c'est"
    ]

    /// A new line starts with a capital if the one it comes from did.
    private static func capitalized(_ text: String, like other: String) -> String {
        guard other.first(where: \.isLetter)?.isUppercase == true,
              let index = text.firstIndex(where: \.isLetter), text[..<index].allSatisfy({ !$0.isNumber }) else { return text }
        return text.replacingCharacters(in: index...index, with: text[index].uppercased())
    }

    // MARK: File

    /// The LRC file with these lines: what isn't a timed line (its title,
    /// its signature…) stays, first.
    static func content(_ rows: [Row], replacing content: String) -> String {
        let timed = try! NSRegularExpression(pattern: #"^\s*\uFEFF?\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\]"#)
        let others = content.components(separatedBy: .newlines).filter { row in
            !row.trimmingCharacters(in: .whitespaces).isEmpty
                && timed.firstMatch(in: row, range: NSRange(row.startIndex..., in: row)) == nil
        }
        return (others + rows.map { stamp($0.time) + $0.text }).joined(separator: "\n") + "\n"
    }

    /// Hundredths, as LRC files have them; thousandths only when needed.
    private static func stamp(_ time: TimeInterval) -> String {
        let thousandths = Int((max(0, time) * 1000).rounded())
        let minutes = thousandths / 60000, seconds = thousandths / 1000 % 60, rest = thousandths % 1000
        return rest % 10 == 0
            ? String(format: "[%02d:%02d.%02d]", minutes, seconds, rest / 10)
            : String(format: "[%02d:%02d.%03d]", minutes, seconds, rest)
    }
}
