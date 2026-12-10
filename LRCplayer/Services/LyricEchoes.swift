import Foundation

/// Echoes: what songs say word for word alike. The lyrics are read as words;
/// the runs of words found in more than one song are kept at their longest
/// and grouped by how many words they share.
enum LyricEchoes {
    /// Fewer words in a row say little ("I love", "je suis").
    static let shortest = 3

    struct Source: Sendable {
        let songID: UUID
        let lyrics: URL
        let title: String
        /// The artist the song counts for.
        let artist: String
    }

    /// Builds the echoes of these songs, reporting how far it is (0 to 1).
    static func build(_ sources: [Source], progress: @escaping @Sendable (Double) -> Void) async -> EchoIndex {
        let count = sources.count
        var texts = [EchoText?](repeating: nil, count: count)
        var words = [[UInt64]](repeating: [], count: count)
        let chunk = max(8, count / 32)
        let chunks = (count + chunk - 1) / chunk
        await withTaskGroup(of: [(Int, EchoText, [UInt64])].self) { group in
            for start in stride(from: 0, to: count, by: chunk) {
                let range = start..<min(count, start + chunk)
                let slice = Array(sources[range])
                group.addTask {
                    var read: [(Int, EchoText, [UInt64])] = []
                    for (offset, source) in slice.enumerated() {
                        if Task.isCancelled { break }
                        if let text = Self.read(source) { read.append((range.lowerBound + offset, text.text, text.words)) }
                    }
                    return read
                }
            }
            var done = 0
            for await part in group {
                for (index, text, list) in part {
                    texts[index] = text
                    words[index] = list
                }
                done += 1
                progress(0.85 * Double(done) / Double(max(1, chunks)))
            }
        }
        guard !Task.isCancelled else { return EchoIndex(texts: [], groups: [:]) }
        let groups = findGroups(words: words, sources: sources)
        progress(1)
        return EchoIndex(texts: texts, groups: groups)
    }

    /// Changes when a song, its lyrics or their file does.
    static func fingerprint(_ sources: [Source]) -> Int {
        var hasher = Hasher()
        for source in sources {
            hasher.combine(source.songID)
            hasher.combine(source.lyrics.path)
            hasher.combine(source.title)
            hasher.combine(source.artist)
            hasher.combine((try? source.lyrics.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        }
        return hasher.finalize()
    }

    // MARK: Reading

    /// Section tags ("[Chorus]") and word timings.
    private static let tags = try! NSRegularExpression(pattern: #"\[[^\]]*\]|<[^>]*>"#)
    /// Credit lines some sources put first ("作词 : …", "Written by: …"):
    /// the same in every song of a writer.
    private static let credit = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:作词|作詞|作曲|编曲|編曲|制作人|监制|監製|词|曲)\s*[:：]|(?i:lyrics|lyricist|composer|composed|written|producer|produced|arranged|arranger|mixed|mastered|paroles|musique)\b[^:：]{0,30}[:：])"#
    )

    private static func read(_ source: Source) -> (text: EchoText, words: [UInt64])? {
        guard var lyrics = LRCParser.parse(url: source.lyrics) else { return nil }
        // Like the games: the talk after the song left out.
        let marks = LyricsMarks.load(for: source.songID)
        if !marks.isEmpty { lyrics = marks.apply(to: lyrics, timings: [:], forGames: true).lyrics }

        var raw: [(text: String, start: TimeInterval?, end: TimeInterval?)] = []
        if lyrics.hasTimedLyrics {
            let timed = lyrics.lines
            for (index, line) in timed.enumerated() where !line.isInstrumentalGap {
                let next = timed[(index + 1)...].first { $0.time > line.time }
                raw.append((line.text, line.time - lyrics.offset, next.map { $0.time - lyrics.offset }))
            }
        } else {
            raw = lyrics.plainText.components(separatedBy: .newlines).map { ($0, nil, nil) }
        }

        var lines: [EchoText.Line] = []
        var words: [UInt64] = []
        var wordLines: [Int32] = []
        for entry in raw {
            let full = NSRange(entry.text.startIndex..., in: entry.text)
            var text = tags.stringByReplacingMatches(in: entry.text, range: full, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Native, so its words are found byte by byte (see EchoWords).
            text.makeContiguousUTF8()
            guard !text.isEmpty,
                  credit.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil else { continue }
            let ranges = EchoWords.ranges(in: text)
            guard !ranges.isEmpty else { continue }
            let line = Int32(lines.count)
            lines.append(EchoText.Line(text: text, start: entry.start.map { max(0, $0) }, end: entry.end, firstWord: words.count))
            for range in ranges {
                words.append(EchoWords.key(text[range]))
                wordLines.append(line)
            }
        }
        guard words.count >= shortest else { return nil }
        return (EchoText(lines: lines, wordLines: wordLines), words)
    }

    // MARK: Finding

    /// A run of words, by where it starts in all the words.
    private struct Gram {
        var hash: UInt64
        var position: Int32
    }

    /// Words in a row hash as `h = h * base + word`: one more word is one
    /// more step.
    private static let base: UInt64 = 0x9E37_79B9_7F4A_7C15

    private static func order(_ a: Gram, _ b: Gram) -> Bool {
        a.hash != b.hash ? a.hash < b.hash : a.position < b.position
    }

    private static func findGroups(words perText: [[UInt64]], sources: [Source]) -> [Int: [EchoGroup]] {
        var words: [UInt64] = []
        var textOf: [Int32] = []
        var textStart = [Int](repeating: 0, count: perText.count)
        var grams: [Gram] = []
        for (text, list) in perText.enumerated() {
            textStart[text] = words.count
            words += list
            textOf += repeatElement(Int32(text), count: list.count)
        }
        grams.reserveCapacity(words.count)
        for (text, list) in perText.enumerated() where list.count >= shortest {
            let start = textStart[text]
            for position in start...(start + list.count - shortest) {
                var hash: UInt64 = 0
                for offset in 0..<shortest { hash = hash &* base &+ words[position + offset] }
                grams.append(Gram(hash: hash, position: Int32(position)))
            }
        }
        grams.sort(by: order)

        let work = versions(grams, textOf: textOf, sources: sources)
        let artists = sources.map { $0.artist.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }

        var levelHash = [UInt64](repeating: 0, count: words.count)
        var activeAt = [Int32](repeating: 0, count: words.count)
        var level = shortest
        var (current, counts) = shared(grams, textOf: textOf, work: work)
        grams = []
        for gram in current {
            levelHash[Int(gram.position)] = gram.hash
            activeAt[Int(gram.position)] = Int32(level)
        }

        var groups: [Int: [EchoGroup]] = [:]
        var nextID = 0
        while !current.isEmpty, level < 400 {
            // One word longer: where this run and the one a word later are
            // both shared.
            var longer: [Gram] = []
            for gram in current {
                let position = Int(gram.position)
                guard position + 1 < words.count, activeAt[position + 1] == Int32(level),
                      textOf[position + 1] == textOf[position] else { continue }
                longer.append(Gram(hash: levelHash[position] &* base &+ words[position + level], position: gram.position))
            }
            longer.sort(by: order)
            let (next, nextCounts) = shared(longer, textOf: textOf, work: work)

            // A run is only worth showing at its longest: not when a longer
            // one is in exactly the same songs.
            var covered = Set<UInt64>()
            var index = 0
            while index < next.count {
                let hash = next[index].hash
                let position = Int(next[index].position)
                let songs = nextCounts[hash]
                if counts[levelHash[position]] == songs { covered.insert(levelHash[position]) }
                if counts[levelHash[position + 1]] == songs { covered.insert(levelHash[position + 1]) }
                while index < next.count, next[index].hash == hash { index += 1 }
            }

            var found: [EchoGroup] = []
            index = 0
            while index < current.count {
                let hash = current[index].hash
                var end = index
                while end < current.count, current[end].hash == hash { end += 1 }
                if !covered.contains(hash),
                   let group = makeGroup(current[index..<end], length: level, id: nextID, words: words, textOf: textOf, textStart: textStart, work: work, artists: artists) {
                    found.append(group)
                    nextID += 1
                }
                index = end
            }
            if !found.isEmpty {
                groups[level] = found.sorted {
                    if $0.members.count != $1.members.count { return $0.members.count > $1.members.count }
                    if $0.artistCount != $1.artistCount { return $0.artistCount > $1.artistCount }
                    return $0.id < $1.id
                }
            }

            for gram in next {
                levelHash[Int(gram.position)] = gram.hash
                activeAt[Int(gram.position)] = Int32(level + 1)
            }
            current = next
            counts = nextCounts
            level += 1
        }
        return groups
    }

    /// The runs found in at least two songs (versions of a song count once),
    /// with how many songs they're in.
    private static func shared(_ grams: [Gram], textOf: [Int32], work: [Int32]) -> ([Gram], [UInt64: Int32]) {
        var kept: [Gram] = []
        var counts: [UInt64: Int32] = [:]
        var works: [Int32] = []
        var index = 0
        while index < grams.count {
            let hash = grams[index].hash
            var end = index
            var lastText: Int32 = -1
            works.removeAll(keepingCapacity: true)
            while end < grams.count, grams[end].hash == hash {
                let text = textOf[Int(grams[end].position)]
                if text != lastText {
                    works.append(work[Int(text)])
                    lastText = text
                }
                end += 1
            }
            if works.count >= 2 {
                works.sort()
                var distinct: Int32 = 1
                for i in 1..<works.count where works[i] != works[i - 1] { distinct += 1 }
                if distinct >= 2 {
                    counts[hash] = distinct
                    kept.append(contentsOf: grams[index..<end])
                }
            }
            index = end
        }
        return (kept, counts)
    }

    /// Versions of a song (remix, live, the same lyrics twice) count as one:
    /// songs that share most of their words, a little less with the same
    /// title.
    private static func versions(_ grams: [Gram], textOf: [Int32], sources: [Source]) -> [Int32] {
        let count = sources.count
        var distinct = [Int32](repeating: 0, count: count)
        var pairs: [UInt64: Int32] = [:]
        var run: [Int32] = []
        var index = 0
        while index < grams.count {
            let hash = grams[index].hash
            run.removeAll(keepingCapacity: true)
            while index < grams.count, grams[index].hash == hash {
                let text = textOf[Int(grams[index].position)]
                if run.last != text { run.append(text) }
                index += 1
            }
            for text in run { distinct[Int(text)] += 1 }
            // Words many songs say tell nothing about versions.
            guard (2...12).contains(run.count) else { continue }
            for a in 0..<(run.count - 1) {
                for b in (a + 1)..<run.count {
                    pairs[UInt64(run[a]) << 32 | UInt64(run[b]), default: 0] += 1
                }
            }
        }

        var parent = Array(0..<count)
        func root(_ x: Int) -> Int {
            var x = x
            while parent[x] != x {
                parent[x] = parent[parent[x]]
                x = parent[x]
            }
            return x
        }
        let titles = sources.map { baseTitle($0.title) }
        for (pair, shared) in pairs where shared >= 6 {
            let a = Int(pair >> 32)
            let b = Int(pair & 0xFFFF_FFFF)
            let smaller = Double(min(distinct[a], distinct[b]))
            let sameTitle = !titles[a].isEmpty && titles[a] == titles[b]
            guard Double(shared) >= smaller * (sameTitle ? 0.3 : 0.6) else { continue }
            let (ra, rb) = (root(a), root(b))
            if ra != rb { parent[max(ra, rb)] = min(ra, rb) }
        }
        return (0..<count).map { Int32(root($0)) }
    }

    /// "Song (Remix) - Live", "Song [feat. X]" and "So-ng" are "song".
    static func baseTitle(_ title: String) -> String {
        var base = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        base = base.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        if let dash = base.range(of: " - ") { base = String(base[..<dash.lowerBound]) }
        base = base.replacingOccurrences(of: #"\s+(feat|ft)\.?\s.*$"#, with: "", options: .regularExpression)
        return String(base.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// One song per version, each checked word for word; nil when the run
    /// is mostly the same word over ("oh oh oh oh").
    private static func makeGroup(_ run: ArraySlice<Gram>, length: Int, id: Int, words: [UInt64], textOf: [Int32],
                                  textStart: [Int], work: [Int32], artists: [String]) -> EchoGroup? {
        guard let first = run.first.map({ Int($0.position) }) else { return nil }
        let phrase = words[first..<(first + length)]
        guard Set(phrase).count >= max(2, (length + 1) / 2) else { return nil }
        var members: [EchoMember] = []
        var seen = Set<Int32>()
        for gram in run {
            let position = Int(gram.position)
            let text = Int(textOf[position])
            guard seen.insert(work[text]).inserted else { continue }
            guard words[position..<(position + length)].elementsEqual(phrase) else { continue }
            members.append(EchoMember(text: text, word: position - textStart[text]))
        }
        guard members.count >= 2 else { return nil }
        let artistCount = Set(members.map { artists[$0.text] }).count
        return EchoGroup(id: id, length: length, members: members, artistCount: artistCount)
    }
}

/// A song's lyrics, read as words.
struct EchoText: Sendable {
    struct Line: Sendable {
        let text: String
        /// When it's sung, in playback time; nil without synced lyrics.
        let start: TimeInterval?
        /// When the next line starts.
        let end: TimeInterval?
        /// Its first word, counted over the whole song.
        let firstWord: Int
    }

    let lines: [Line]
    /// The line each word is in.
    let wordLines: [Int32]

    func line(ofWord word: Int) -> Int {
        Int(wordLines[min(max(0, word), wordLines.count - 1)])
    }
}

/// Where a run of words is in one song.
struct EchoMember: Hashable, Sendable {
    /// The song, by its place in the index.
    let text: Int
    /// Its first word, counted over the whole song.
    let word: Int
}

/// The same words in a row, in several songs.
struct EchoGroup: Identifiable, Sendable {
    let id: Int
    let length: Int
    let members: [EchoMember]
    let artistCount: Int
}

struct EchoIndex: Sendable {
    /// Per song, in the order they were given; nil when its lyrics can't be read.
    let texts: [EchoText?]
    /// The echoes by how many words they share, most songs first.
    let groups: [Int: [EchoGroup]]
}

/// Words the same way when looking for echoes and when showing them.
enum EchoWords {
    static func ranges(in text: String) -> [Range<String.Index>] {
        // The system's word finder is slow (most of the time Echoes takes):
        // most lines need only the simple rules below.
        if let ranges = simpleRanges(in: text) { return ranges }
        var ranges: [Range<String.Index>] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            ranges.append(range)
        }
        return ranges
    }

    /// How a character takes part in a word (Unicode's word boundaries,
    /// UAX #29), for the characters most lyrics are written with.
    private enum Kind: UInt8 {
        case letter, digit
        /// Joins letters to letters and digits to digits: . ' ‘ ’
        case midLetterOrNumber
        /// Joins digits only: , ;
        case midNumber
        case other
    }

    /// Words as `enumerateSubstrings(.byWords)` finds them, at a fraction of
    /// its cost, when every character is one whose rules are simple; nil
    /// otherwise. Checked against it on millions of strings. Left to it: "?"
    /// (it then guesses the language, and may split words differently),
    /// ":", "_", accents written apart, and every other script.
    private static func simpleRanges(in text: String) -> [Range<String.Index>]? {
        let found = text.utf8.withContiguousStorageIfAvailable { bytes -> [Int]? in
            let count = bytes.count
            var kinds: [Kind] = []
            // Where each character starts, in bytes; one more for the end.
            var starts: [Int] = []
            kinds.reserveCapacity(count)
            starts.reserveCapacity(count + 1)
            var offset = 0
            while offset < count {
                let byte = bytes[offset]
                let kind: Kind
                var length = 1
                switch byte {
                case 0x41...0x5A, 0x61...0x7A: kind = .letter
                case 0x30...0x39: kind = .digit
                case 0x27, 0x2E: kind = .midLetterOrNumber
                case 0x2C, 0x3B: kind = .midNumber
                case 0x20...0x26, 0x28...0x2B, 0x2D, 0x2F, 0x3C...0x3E, 0x40, 0x5B...0x5E, 0x60, 0x7B...0x7E:
                    kind = .other
                case 0xC2:
                    // « » and the no-break space.
                    guard offset + 1 < count, [0xA0, 0xAB, 0xBB].contains(bytes[offset + 1]) else { return nil }
                    kind = .other
                    length = 2
                case 0xC3:
                    // Latin-1 letters, × and ÷ left out.
                    guard offset + 1 < count else { return nil }
                    let next = bytes[offset + 1]
                    guard (0x80...0xBF).contains(next), next != 0x97, next != 0xB7 else { return nil }
                    kind = .letter
                    length = 2
                case 0xC5:
                    // Œ œ
                    guard offset + 1 < count, bytes[offset + 1] == 0x92 || bytes[offset + 1] == 0x93 else { return nil }
                    kind = .letter
                    length = 2
                case 0xE2:
                    // ‘ ’ join; – — “ ” … don't.
                    guard offset + 2 < count, bytes[offset + 1] == 0x80 else { return nil }
                    switch bytes[offset + 2] {
                    case 0x98, 0x99: kind = .midLetterOrNumber
                    case 0x93, 0x94, 0x9C, 0x9D, 0xA6: kind = .other
                    default: return nil
                    }
                    length = 3
                default:
                    return nil
                }
                kinds.append(kind)
                starts.append(offset)
                offset += length
            }
            starts.append(count)

            // Pairs of byte offsets: where each word starts and ends.
            var bounds: [Int] = []
            let total = kinds.count
            var index = 0
            while index < total {
                let kind = kinds[index]
                guard kind == .letter || kind == .digit else {
                    index += 1
                    continue
                }
                var last = index
                while last + 1 < total {
                    let next = kinds[last + 1]
                    if next == .letter || next == .digit {
                        last += 1
                        continue
                    }
                    guard last + 2 < total else { break }
                    let here = kinds[last]
                    let after = kinds[last + 2]
                    let joins = here == after
                        && (next == .midLetterOrNumber || (next == .midNumber && here == .digit))
                    guard joins else { break }
                    last += 2
                }
                bounds.append(starts[index])
                bounds.append(starts[last + 1])
                index = last + 1
            }
            return bounds
        }
        guard let bounds = found ?? nil else { return nil }
        let utf8 = text.utf8
        var ranges: [Range<String.Index>] = []
        ranges.reserveCapacity(bounds.count / 2)
        var pair = 0
        while pair < bounds.count {
            let lower = utf8.index(utf8.startIndex, offsetBy: bounds[pair])
            let upper = utf8.index(utf8.startIndex, offsetBy: bounds[pair + 1])
            ranges.append(lower..<upper)
            pair += 2
        }
        return ranges
    }

    /// Case, accents, width and apostrophes left out: "Don’t" is "dont".
    static func key(_ word: Substring) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        // Plain ASCII folds to lowercase: no need to ask Foundation.
        let ascii = word.utf8.withContiguousStorageIfAvailable { bytes -> UInt64? in
            var hash = hash
            for byte in bytes {
                guard byte < 0x80 else { return nil }
                if byte == 0x27 { continue }
                let lower = (0x41...0x5A).contains(byte) ? byte | 0x20 : byte
                hash = (hash ^ UInt64(lower)) &* 0x0000_0100_0000_01B3
            }
            return hash
        }
        if let ascii, let ascii { return ascii }
        for scalar in word.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).unicodeScalars {
            if scalar == "'" || scalar == "\u{2019}" { continue }
            hash = (hash ^ UInt64(scalar.value)) &* 0x0000_0100_0000_01B3
        }
        return hash
    }
}
