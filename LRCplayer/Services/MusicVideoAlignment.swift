import Foundation

/// Where a song starts in its clip, found once per video from what YouTube
/// says about it (the clip's sound itself can't be reached here).
struct MusicVideoDetection: Codable, Equatable {
    enum Source: String, Codable {
        /// The clip's captions lined up with the song's synced lyrics.
        case lyrics
        /// Timestamps in the video's description.
        case chapters
        /// Where the music starts in YouTube's automatic captions.
        case musicStart
    }

    var videoID: String
    /// Seconds into the clip at the song's start; nil: nothing found.
    var start: TimeInterval?
    var source: Source?
}

enum MusicVideoAligner {
    struct Input: Sendable {
        var videoID: String
        var title: String
        var duration: TimeInterval
        /// Synced lyrics, in song time.
        var lines: [(time: TimeInterval, text: String)]
    }

    static func detect(_ input: Input) async -> MusicVideoDetection {
        var result = MusicVideoDetection(videoID: input.videoID)
        guard let player = await playerInfo(input.videoID) else { return result }

        let tracks = captionTracks(in: player)
        var automatic: [Word]?
        // The song's own lyrics first: to the tenth of a second.
        if input.lines.count >= 4 {
            for track in tracks.prefix(4) {
                guard let words = await captionWords(track.url) else { continue }
                if track.isAutomatic { automatic = words }
                if let start = lyricsAlignment(words, lines: input.lines) {
                    result.start = start
                    result.source = .lyrics
                    return result
                }
            }
        }
        let description = ((player["videoDetails"] as? [String: Any])?["shortDescription"] as? String) ?? ""
        if let start = chaptersStart(description, title: input.title, duration: input.duration) {
            result.start = start
            result.source = .chapters
            return result
        }
        if automatic == nil, let track = tracks.first(where: \.isAutomatic) {
            automatic = await captionWords(track.url)
        }
        if let automatic, let start = musicStart(automatic) {
            result.start = start
            result.source = .musicStart
        }
        return result
    }

    // MARK: YouTube

    private static func playerInfo(_ videoID: String) async -> [String: Any]? {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The iOS app's client: its captions load without a web token.
        let body: [String: Any] = [
            "context": ["client": ["clientName": "IOS", "clientVersion": "20.10.4", "hl": "en"]],
            "videoId": videoID
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private struct Track { var url: URL; var isAutomatic: Bool }

    /// The automatic track first (word by word), then the others in the
    /// clip's language.
    private static func captionTracks(in player: [String: Any]) -> [Track] {
        let list = ((player["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any])?["captionTracks"] as? [[String: Any]] ?? []
        let automatic = list.first { $0["kind"] as? String == "asr" }
        let language = (automatic?["languageCode"] as? String).map { String($0.prefix(2)) }
        let others = list.filter { $0["kind"] as? String != "asr" }
            .sorted { a, b in
                let aSame = (a["languageCode"] as? String)?.hasPrefix(language ?? "-") == true
                let bSame = (b["languageCode"] as? String)?.hasPrefix(language ?? "-") == true
                return aSame && !bSame
            }
        return ([automatic].compactMap { $0 } + others).compactMap { track in
            guard let base = track["baseUrl"] as? String, let url = URL(string: base + "&fmt=json3") else { return nil }
            return Track(url: url, isAutomatic: track["kind"] as? String == "asr")
        }
    }

    /// A caption word; only a cue's (or an automatic word's) first one is timed.
    struct Word { var text: String; var time: TimeInterval?; var isMusicTag: Bool }

    private static func captionWords(_ url: URL) async -> [Word]? {
        guard let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 12)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = json["events"] as? [[String: Any]] else { return nil }
        var words: [Word] = []
        for event in events {
            guard let start = event["tStartMs"] as? Double, let segs = event["segs"] as? [[String: Any]] else { continue }
            for seg in segs {
                guard let text = seg["utf8"] as? String else { continue }
                let time = (start + (seg["tOffsetMs"] as? Double ?? 0)) / 1000
                if isMusicTag(text) {
                    words.append(Word(text: "", time: time, isMusicTag: true))
                    continue
                }
                for (index, word) in normalizedWords(text).enumerated() {
                    words.append(Word(text: word, time: index == 0 ? time : nil, isMusicTag: false))
                }
            }
        }
        return words.isEmpty ? nil : words
    }

    private static func isMusicTag(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard lower.contains("[") || lower.contains("♪") else { return false }
        if lower.trimmingCharacters(in: .whitespacesAndNewlines).allSatisfy({ "♪[] ".contains($0) }) { return true }
        return ["music", "musique", "música", "musica", "musik", "muziek", "музыка", "音楽", "음악"].contains { lower.contains("[\($0)") }
    }

    // MARK: Matching

    static func normalizedWords(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: "'", with: "")
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// Every lyric line's first three words looked up in the captions: the
    /// shift most of them agree on (repeated choruses vote elsewhere, apart).
    static func lyricsAlignment(_ words: [Word], lines: [(time: TimeInterval, text: String)]) -> TimeInterval? {
        var captionAnchors: [String: [TimeInterval]] = [:]
        for index in words.indices {
            guard let time = words[index].time, index + 2 < words.count else { continue }
            let gram = words[index...index + 2].map(\.text)
            guard !gram.contains("") else { continue }
            captionAnchors[gram.joined(separator: " "), default: []].append(time)
        }
        var votes: [(delta: TimeInterval, line: Int)] = []
        var anchoredLines = 0
        for (index, line) in lines.enumerated() {
            let lineWords = normalizedWords(line.text)
            guard lineWords.count >= 3 else { continue }
            anchoredLines += 1
            for time in captionAnchors[lineWords.prefix(3).joined(separator: " ")] ?? [] {
                votes.append((time - line.time, index))
            }
        }
        guard votes.count >= 3 else { return nil }
        votes.sort { $0.delta < $1.delta }
        // The densest 0.6 s window, counted in distinct lines.
        var best: ArraySlice<(delta: TimeInterval, line: Int)> = []
        var bestLines = 0
        var low = 0
        for high in votes.indices {
            while votes[high].delta - votes[low].delta > 0.6 { low += 1 }
            let window = votes[low...high]
            let count = Set(window.map(\.line)).count
            if count > bestLines { bestLines = count; best = window }
        }
        guard bestLines >= 3, Double(bestLines) >= Double(anchoredLines) * 0.2 else { return nil }
        let deltas = best.map(\.delta).sorted()
        return (deltas[deltas.count / 2] * 100).rounded() / 100
    }

    /// "1:05 Song Title", "Intro 0:00 / Song 0:48", "3:40 Outro"…
    static func chaptersStart(_ description: String, title: String, duration: TimeInterval) -> TimeInterval? {
        let pattern = try! NSRegularExpression(pattern: #"(?:(\d{1,2}):)?(\d{1,2}):(\d{2})"#)
        var chapters: [(time: TimeInterval, label: [String])] = []
        for line in description.components(separatedBy: .newlines) {
            let range = NSRange(line.startIndex..., in: line)
            guard let match = pattern.firstMatch(in: line, range: range) else { continue }
            func number(_ group: Int) -> Double {
                guard let r = Range(match.range(at: group), in: line) else { return 0 }
                return Double(line[r]) ?? 0
            }
            let time = number(1) * 3600 + number(2) * 60 + number(3)
            let label = normalizedWords(pattern.stringByReplacingMatches(in: line, range: range, withTemplate: " "))
            chapters.append((time, label))
        }
        // Chapters start at 0:00, as YouTube's do.
        guard chapters.count >= 2, chapters.contains(where: { $0.time == 0 }) else { return nil }
        let titleWords = normalizedWords(title.components(separatedBy: CharacterSet(charactersIn: "([")).first ?? title)
        if !titleWords.isEmpty, let song = chapters.first(where: { chapter in
            let label = chapter.label.joined(separator: " ")
            return label.contains(titleWords.joined(separator: " "))
        }) {
            return song.time
        }
        let intro: Set<String> = ["intro", "introduction", "prologue", "opening", "skit"]
        let outro: Set<String> = ["outro", "credits", "credit", "ending", "epilogue", "generique", "end", "fin"]
        let music: Set<String> = ["song", "music", "musique", "chanson", "clip"]
        if let index = chapters.firstIndex(where: { $0.time == 0 && !intro.isDisjoint(with: $0.label) }),
           index + 1 < chapters.count, outro.isDisjoint(with: chapters[index + 1].label) {
            return chapters[index + 1].time
        }
        if let song = chapters.first(where: { $0.time > 0 && !music.isDisjoint(with: $0.label) }) {
            return song.time
        }
        if duration > 0, let end = chapters.first(where: { $0.time > 0 && !outro.isDisjoint(with: $0.label) }) {
            return max(0, end.time - duration)
        }
        return nil
    }

    /// Talk before the first music tag: an opening scene that long. Music
    /// from the first seconds: the song starts with the clip.
    static func musicStart(_ words: [Word]) -> TimeInterval? {
        guard let first = words.first(where: \.isMusicTag)?.time else { return nil }
        let spokenBefore = words.filter { !$0.isMusicTag && ($0.time ?? .infinity) < first }.count
        if first < 3 { return 0 }
        return spokenBefore >= 3 ? (first * 10).rounded() / 10 : nil
    }
}
