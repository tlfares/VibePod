import Foundation
import NaturalLanguage

/// Names as people say them: no case, accents or punctuation, "&" as "and".
enum AssistantText {
    static func normalize(_ text: String) -> String {
        let folded = text
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
        var result = ""
        var lastWasSpace = true
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace, scalar != "'", scalar != "’", scalar != "." {
                result.append(" ")
                lastWasSpace = true
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Without spaces: "AC/DC", "ACDC" and "AC DC" meet.
    static func compact(_ normalized: String) -> String {
        normalized.replacingOccurrences(of: " ", with: "")
    }

    /// The title without its version marks: "By Degrees (2013)", "By Degrees
    /// redux" and "By Degrees - Live" all give "by degrees".
    static func baseTitle(_ title: String) -> String {
        var text = title.replacingOccurrences(of: "\\([^)]*\\)|\\[[^\\]]*\\]", with: " ", options: .regularExpression)
        if let dash = text.range(of: " - ") { text = String(text[..<dash.lowerBound]) }
        var words = normalize(text).split(separator: " ").map(String.init)
        while words.count > 1, let last = words.last, versionWords.contains(last) || (last.count == 4 && Int(last) != nil) {
            words.removeLast()
        }
        return words.isEmpty ? normalize(title) : words.joined(separator: " ")
    }

    private static let versionWords: Set<String> = [
        "redux", "remix", "remixed", "mix", "live", "version", "acoustic", "acoustique", "demo", "edit", "remaster",
        "remastered", "reprise", "rerecorded", "recorded", "re", "radio", "extended", "alt", "alternate", "take",
        "mono", "stereo", "instrumental", "unplugged", "session", "sessions", "rework", "reworked", "redo", "new",
    ]

    /// `needle` appears in `haystack` as whole words.
    static func containsWords(_ haystack: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return false }
        return " \(haystack) ".contains(" \(needle) ")
    }

    /// 1 for the same text, 0 for nothing in common (edit distance, on the
    /// compact forms so a speech recognizer's split words still meet).
    static func similarity(_ lhs: String, _ rhs: String) -> Double {
        let a = Array(compact(lhs)), b = Array(compact(rhs))
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[b.count]) / Double(max(a.count, b.count))
    }

    /// The candidates `wanted` names: exact first, then whole words inside
    /// (with `widen`, both), then close spellings.
    static func match(_ wanted: String, in candidates: [String], widen: Bool = false) -> [String] {
        let key = normalize(wanted)
        guard !key.isEmpty else { return [] }
        let compactKey = compact(key)
        let exact = candidates.filter { $0 == key || compact($0) == compactKey }
        let inside = candidates.filter { candidate in
            containsWords(candidate, key) || (candidate.count >= 4 && containsWords(key, candidate) && key.split(separator: " ").count <= 4)
        }
        if !exact.isEmpty { return widen ? Array(Set(exact + inside)) : exact }
        if !inside.isEmpty { return inside }
        let scored = candidates.map { ($0, similarity($0, key)) }.filter { $0.1 >= 0.78 }
        if let best = scored.map(\.1).max() { return scored.filter { $0.1 >= best - 0.02 }.map(\.0) }
        // Then names that sound the same however they were spelled: speech
        // in one language writes names from another its own way ("beau
        // beurre" for Bo Burnham). Only the closest one, never a family.
        let sound = skeleton(key)
        guard sound.count >= 3 else { return [] }
        let heard = candidates.compactMap { candidate -> (String, Double)? in
            let other = skeleton(candidate)
            guard other.first == sound.first else { return nil }
            let score = similarity(other, sound)
            return score >= 0.6 ? (candidate, score + similarity(candidate, key) / 10) : nil
        }
        guard let best = heard.max(by: { $0.1 < $1.1 }) else { return [] }
        return heard.filter { $0.1 >= best.1 - 0.01 }.map(\.0)
    }

    /// The consonants as heard, whatever the spelling: "beau beurre" and
    /// "bo burnham" give "bbr" and "bbrnm".
    static func skeleton(_ normalized: String) -> String {
        normalized.split(separator: " ").map { word -> String in
            var word = String(word)
            for (from, to) in [("ph", "f"), ("ch", "x"), ("sh", "x"), ("ck", "k"), ("qu", "k"), ("c", "k"), ("q", "k"), ("z", "s"), ("y", "i"), ("w", "v")] {
                word = word.replacingOccurrences(of: from, with: to)
            }
            var sound = ""
            for letter in word where !"aeiouh".contains(letter) && sound.last != letter { sound.append(letter) }
            return sound
        }.joined()
    }

    /// What a spoken genre may be called in the library.
    static let genreSynonyms: [String: [String]] = [
        "rap": ["hip hop", "hip hop rap", "rap francais", "french rap", "trap"],
        "hip hop": ["rap", "hip hop rap"],
        "rap francais": ["rap", "french rap", "hip hop rap"],
        "electro": ["electronic", "electronica", "dance", "house", "techno", "edm"],
        "electronique": ["electronic", "electronica", "dance", "house", "techno"],
        "rnb": ["r and b", "rhythm and blues", "soul", "r and b soul"],
        "variete": ["variete francaise", "french pop", "chanson", "chanson francaise", "pop"],
        "classique": ["classical"],
        "metal": ["heavy metal", "hard rock"],
        "reggaeton": ["latin", "latin urban", "reggaeton"],
        "k pop": ["kpop", "k pop"],
        "film": ["soundtrack", "original score", "bande originale"],
        "bo": ["soundtrack", "original score"]
    ]
}

/// The library as the assistant sees it for one request: matching, digests
/// and lookups. Built fresh for each turn (cheap), read on the main actor.
@MainActor
final class AssistantLibrary {
    let songs: [Song]
    let playlists: [Playlist]
    let nowPlaying: Song?
    private let libraryService: LibraryService
    private let player: MusicPlayerService
    private let history = AutolistEngine.HistoryCounts()
    /// What the library analysis measured, if it ran.
    private let sound = LibrarySoundAnalysis.storedProfiles()

    private lazy var artistKeys: [UUID: (artist: String, albumArtist: String)] = Dictionary(uniqueKeysWithValues: songs.map {
        ($0.id, (AssistantText.normalize($0.artist), AssistantText.normalize(LibraryIndex.artistName(for: $0))))
    })
    private lazy var allArtistKeys: [String] = Array(Set(artistKeys.values.flatMap { [$0.artist, $0.albumArtist] }))
    private lazy var songsByID: [UUID: Song] = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

    /// "Title — Artist (Album, 2016)": the album and year tell a redux or a
    /// live version from the original.
    func label(_ title: String, _ artist: String, id: UUID? = nil) -> String {
        guard let song = id.flatMap({ songsByID[$0] }) else { return "\(title) — \(artist)" }
        return "\(title) — \(artist) (\(song.album)\(song.year > 0 ? ", \(song.year)" : ""))"
    }

    func label(_ song: Song) -> String {
        label(song.title, song.artist, id: song.id)
    }

    private func albumLabel(_ song: Song) -> String {
        "\(song.album) — \(LibraryIndex.artistName(for: song))\(song.year > 0 ? " (\(song.year))" : "")"
    }

    /// Songs without a genre tag: the files say nothing, the user's taste does.
    private static let unknownGenre = "Unknown"

    lazy var genreKeys: [UUID: String] = Dictionary(uniqueKeysWithValues: songs.map {
        ($0.id, AssistantText.normalize(AutolistEngine.genreName(of: $0)))
    })

    init(libraryService: LibraryService, player: MusicPlayerService) {
        self.libraryService = libraryService
        self.player = player
        songs = libraryService.songs
        playlists = libraryService.playlists
        nowPlaying = player.currentSong
    }

    // MARK: Matching

    struct Resolution {
        var songs: [Song] = []
        /// What couldn't be found, as the user would read it.
        var missing: [String] = []
    }

    func playlist(named name: String) -> Playlist? {
        let names = playlists.map { AssistantText.normalize($0.name) }
        guard let key = AssistantText.match(name, in: names).first else { return nil }
        return playlists.first { AssistantText.normalize($0.name) == key }
    }

    /// The display names (as the library writes them) `wanted` points at.
    func artistNames(matching wanted: String) -> [String] {
        let keys = Set(AssistantText.match(wanted, in: allArtistKeys, widen: true))
        guard !keys.isEmpty else { return [] }
        var names: [String] = []
        for song in songs {
            let name = LibraryIndex.artistName(for: song)
            // A merged profile's own name finds its main artist too.
            let tagged = LibraryIndex.taggedArtistName(for: song)
            if keys.contains(AssistantText.normalize(name)) || keys.contains(AssistantText.normalize(tagged)), !names.contains(name) { names.append(name) }
        }
        return names
    }

    func genreNames(matching wanted: String) -> [String] {
        let keys = genreKeySet(for: wanted)
        var names: [String] = []
        for song in songs where keys.contains(genreKeys[song.id] ?? "") {
            let name = AutolistEngine.genreName(of: song)
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    private func genreKeySet(for wanted: String) -> Set<String> {
        let candidates = Array(Set(genreKeys.values))
        var keys = Set(AssistantText.match(wanted, in: candidates, widen: true))
        if keys.isEmpty {
            for synonym in AssistantText.genreSynonyms[AssistantText.normalize(wanted)] ?? [] {
                keys.formUnion(AssistantText.match(synonym, in: candidates, widen: true))
            }
        }
        return keys
    }

    private func artistKeySet(for wanted: String) -> Set<String> {
        Set(AssistantText.match(wanted, in: allArtistKeys, widen: true))
    }

    func resolve(_ query: SongQuery) -> Resolution {
        var result = Resolution()
        let french = AssistantService.prefersFrench
        if query.nowPlaying == true {
            if let nowPlaying { result.songs = [nowPlaying] } else { result.missing.append(french ? "le son en cours (rien ne joue)" : "the current song (nothing is playing)") }
            return result
        }

        var pool = songs
        var playlistOrder: [UUID]?

        if let names = query.playlists?.nonEmpty {
            var ids: [UUID] = []
            for name in names {
                if let playlist = playlist(named: name) {
                    ids += playlist.songs.filter { !ids.contains($0) }
                } else {
                    result.missing.append("playlist “\(name)”")
                }
            }
            let set = Set(ids)
            pool = pool.filter { set.contains($0.id) }
            playlistOrder = ids
        }

        if let artists = query.artists?.nonEmpty {
            var keys = Set<String>()
            for artist in artists {
                let found = artistKeySet(for: artist)
                if found.isEmpty { result.missing.append((french ? "l’artiste " : "artist ") + "“\(artist)”") }
                keys.formUnion(found)
            }
            pool = pool.filter { song in
                guard let key = artistKeys[song.id] else { return false }
                return keys.contains(key.artist) || keys.contains(key.albumArtist)
                    || keys.contains { AssistantText.containsWords(key.artist, $0) }
            }
        }

        if let excluded = query.excludeArtists?.nonEmpty {
            let keys = Set(excluded.flatMap(artistKeySet(for:)))
            pool = pool.filter { song in
                guard let key = artistKeys[song.id] else { return true }
                return !keys.contains(key.artist) && !keys.contains(key.albumArtist)
            }
        }

        if let albums = query.albums?.nonEmpty {
            let candidates = Array(Set(pool.map { AssistantText.normalize($0.album) }))
            var keys = Set<String>()
            for album in albums {
                let found = AssistantText.match(album, in: candidates)
                if found.isEmpty { result.missing.append((french ? "l’album " : "album ") + "“\(album)”") }
                keys.formUnion(found)
            }
            pool = pool.filter { keys.contains(AssistantText.normalize($0.album)) }
        }

        if let genres = query.genres?.nonEmpty {
            var keys = Set<String>()
            for genre in genres {
                let found = genreKeySet(for: genre)
                if found.isEmpty { result.missing.append((french ? "le genre " : "genre ") + "“\(genre)”") }
                keys.formUnion(found)
            }
            pool = pool.filter { keys.contains(genreKeys[$0.id] ?? "") }
        }

        // Songs about a subject, the closest first: those whose title or
        // lyrics summary says it, then those that use the most of its words.
        var relevance: [UUID: Int]?
        // "Songs with French in them": lines sung in that language, not
        // songs that talk about France.
        if let subjects = query.about?.nonEmpty, let language = Self.language(in: subjects) {
            var counts: [UUID: Int] = [:]
            let isWhole = Self.asksWholeSongs(subjects)
            for song in pool {
                // "Mes sons en français": sung in it, not a line or two.
                if isWhole {
                    if LyricsTextIndex.shared.mainLanguage(of: song) == language { counts[song.id] = 1 }
                    continue
                }
                let lines = LyricsTextIndex.shared.foreignLines(for: song, in: language)
                if !lines.isEmpty { counts[song.id] = lines.count }
            }
            pool = pool.filter { counts[$0.id] != nil }
            relevance = counts
            if pool.isEmpty { result.missing.append(french ? "des paroles dans cette langue" : "lyrics in that language") }
        } else if let subjects = query.about?.nonEmpty {
            let scores = subjectScores(of: pool, subjects)
            let read = Self.readSubjects[Self.subjectKey(subjects)]
            pool = pool.filter { scores[$0.id] != nil && read?.contains($0.id) != false }
            relevance = scores
            if pool.isEmpty { result.missing.append((french ? "des sons sur " : "songs about ") + "“\(subjects.joined(separator: "”, “"))”") }
        }

        if query.yearFrom != nil || query.yearTo != nil {
            let from = query.yearFrom ?? 0, to = query.yearTo ?? 9999
            pool = pool.filter { $0.year > 0 && $0.year >= min(from, to) && $0.year <= max(from, to) }
        }

        if let interval = query.playedInterval {
            let plays = history.plays(in: interval)
            pool = pool.filter { (plays[$0.id] ?? 0) > 0 }
            if pool.isEmpty {
                result.missing.append((french ? "des écoutes du " : "plays from ") + query.playedText(french: french))
            }
        }

        if query.withLyrics == false { pool = pool.filter { $0.lrcFilePath == nil } }
        if query.withLyrics == true {
            pool = pool.filter { $0.lrcFilePath != nil }
        }

        if let from = query.songMinutesFrom { pool = pool.filter { $0.duration >= Double(from * 60) } }
        if let to = query.songMinutesTo { pool = pool.filter { $0.duration > 0 && $0.duration <= Double(to * 60) } }

        if let words = query.titleWords?.nonEmpty {
            pool = pool.filter { song in
                let title = AssistantText.normalize(song.title)
                return words.contains { AssistantText.containsWords(title, AssistantText.normalize($0)) }
            }
            if pool.isEmpty { result.missing.append("“\(words.joined(separator: "”, “"))”") }
        }

        if let mood = query.mood {
            if sound.isEmpty { result.missing.append(french ? "l’ambiance des sons (la bibliothèque n’est pas analysée, dans Stats)" : "song moods (the library hasn't been analyzed in Stats)") }
            // A leaning, not a wall: an artist with no calm song still gives
            // their calmest third for a sleep mix.
            let measured = pool.filter { sound[$0.id] != nil }
            // Songs not analyzed yet stay in when most of the pool isn't:
            // otherwise the few measured albums would make the whole mix.
            let unmeasured = measured.count * 2 < pool.count ? pool.filter { sound[$0.id] == nil } : []
            let exact = measured.filter { sound[$0.id]?.mood.rawValue == mood.rawValue }
            if exact.count >= min(8, max(1, measured.count / 4)) {
                pool = exact
            } else {
                let byEnergy = measured.sorted { sound[$0.id]!.energy < sound[$1.id]!.energy }
                let third = max(1, Int((Double(byEnergy.count) / 3).rounded(.up)))
                switch mood {
                case .calm: pool = Array(byEnergy.prefix(third))
                case .energetic: pool = Array(byEnergy.suffix(third))
                case .balanced: pool = Array(byEnergy.dropFirst(third / 2).prefix(third * 2))
                }
            }
            // The most fitting first, cut to the mix's length: a calm mix
            // is the calmest songs (shuffled after), not any calm one.
            let wanted = query.limit ?? max(40, (query.minutes ?? 0) / 2)
            if pool.count > wanted, query.sort == nil || query.sort == .random {
                let energy = { (song: Song) in self.sound[song.id]?.energy ?? 0.5 }
                switch mood {
                case .calm: pool = Array(pool.sorted { energy($0) < energy($1) }.prefix(wanted))
                case .energetic: pool = Array(pool.sorted { energy($0) > energy($1) }.prefix(wanted))
                case .balanced: pool = Array(pool.sorted { abs(energy($0) - 0.52) < abs(energy($1) - 0.52) }.prefix(wanted))
                }
            }
            pool += unmeasured.prefix(max(0, wanted - pool.count))
        }
        if query.bpmFrom != nil || query.bpmTo != nil {
            if sound.isEmpty { result.missing.append(french ? "le tempo des sons (la bibliothèque n’est pas analysée, dans Stats)" : "tempos (the library hasn't been analyzed in Stats)") }
            let from = Double(query.bpmFrom ?? 0), to = Double(query.bpmTo ?? 999)
            let inRange = pool.filter { song in
                guard let bpm = sound[song.id]?.bpm, bpm > 0 else { return false }
                return bpm >= min(from, to) && bpm <= max(from, to)
            }
            // Nothing in range: the closest tempos rather than nothing.
            if !inRange.isEmpty || sound.isEmpty {
                pool = inRange
            } else {
                let middle = (min(from, to) + min(max(from, to), 220)) / 2
                let distance = { (song: Song) in abs((self.sound[song.id]?.bpm ?? 0) - middle) }
                let measured = pool.filter { (sound[$0.id]?.bpm ?? 0) > 0 }.sorted { distance($0) < distance($1) }
                pool = Array(measured.prefix(max(1, measured.count / 3)))
            }
        }

        if query.versions == true {
            // Every version: songs grouped by artist and title without its version marks.
            let groups = Dictionary(grouping: pool) { versionKey(of: $0) }
            if let titles = query.titles?.nonEmpty {
                let candidates = Array(Set(pool.map { AssistantText.baseTitle($0.title) }))
                var picked: [Song] = []
                for title in titles {
                    let keys = Set(AssistantText.match(AssistantText.baseTitle(title), in: candidates))
                    let found = pool.filter { keys.contains(AssistantText.baseTitle($0.title)) }
                    if found.isEmpty { result.missing.append((french ? "le son " : "song ") + "“\(title)”") }
                    for song in found where !picked.contains(song) { picked.append(song) }
                }
                pool = picked
            } else {
                pool = pool.filter { (groups[versionKey(of: $0)]?.count ?? 0) > 1 }
            }
        } else if let titles = query.titles?.nonEmpty {
            var picked: [Song] = []
            for title in titles {
                let candidates = Array(Set(pool.map { AssistantText.normalize($0.title) }))
                let keys = Set(AssistantText.match(title, in: candidates))
                let found = pool.filter { keys.contains(AssistantText.normalize($0.title)) }
                if found.isEmpty { result.missing.append((french ? "le son " : "song ") + "“\(title)”") }
                // One version of each song, the most played.
                var seen = Set<String>()
                for song in found.sorted(by: { $0.playCount > $1.playCount }) {
                    let key = AssistantText.normalize(song.title) + "|" + (artistKeys[song.id]?.albumArtist ?? "")
                    if seen.insert(key).inserted, !picked.contains(song) { picked.append(song) }
                }
            }
            pool = picked
        }

        var sort = query.sort ?? (query.versions == true ? .title : nil)
        var limit = query.limit
        // A length cuts the mix by itself.
        if limit == nil, query.minutes != nil { limit = 500 }
        if query.likeNowPlaying == true {
            if let seed = nowPlaying {
                let genre = genreKeys[seed.id] ?? ""
                let artist = artistKeys[seed.id]?.albumArtist ?? ""
                pool = pool.filter { song in
                    guard song.id != seed.id else { return false }
                    let sameArtist = artistKeys[song.id]?.albumArtist == artist
                    let sameGenre = !genre.isEmpty && genre != "unknown" && genreKeys[song.id] == genre
                    let closeYears = seed.year == 0 || song.year == 0 || abs(song.year - seed.year) <= 6
                    return (sameGenre && closeYears) || sameArtist
                }
                sort = sort ?? .random
                limit = limit ?? 30
            } else {
                result.missing.append(french ? "le son en cours (rien ne joue)" : "the current song (nothing is playing)")
            }
        }

        let isRanking = [.mostPlayed, .leastPlayed, .recentlyPlayed, .recentlyAdded, .neverPlayed, .forgotten].contains(sort)
        if limit == nil, sort == .mostEnergetic || sort == .calmest { limit = 30 }
        let hasFilters = query.artists != nil || query.albums != nil || query.genres != nil || query.playlists != nil || query.mood != nil
            || query.titles != nil || query.yearFrom != nil || query.yearTo != nil || query.versions == true
        if limit == nil, isRanking { limit = 25 }
        if limit == nil, sort == .random, !hasFilters { limit = 50 }
        if limit == nil, relevance != nil, sort == nil || sort == .random, !Self.asksWholeSongs(query.about ?? []) { limit = 40 }

        result.songs = sorted(pool, by: sort, period: query.period, playlistOrder: playlistOrder)
        if sort == .mostPlayed, let interval = query.playedInterval {
            let plays = history.plays(in: interval)
            result.songs = pool.sorted { (plays[$0.id] ?? 0, $0.playCount) > (plays[$1.id] ?? 0, $1.playCount) }
        }
        // Several artists asked together: a mix, not one after the other.
        if (query.artists?.count ?? 0) > 1, sort == .random || sort == nil, playlistOrder == nil {
            result.songs = interleaved(Dictionary(grouping: result.songs) { artistKeys[$0.id]?.albumArtist ?? "" }.values.map { Array($0) })
        }
        // A shuffled mix draws from every album, not mostly the biggest one.
        if sort == .random || sort == nil, playlistOrder == nil, query.albums == nil, query.titles == nil, query.versions != true {
            let byArtist = Dictionary(grouping: result.songs) { artistKeys[$0.id]?.albumArtist ?? "" }
            let spread = byArtist.values.map { songs in
                interleaved(Dictionary(grouping: songs) { AssistantText.normalize($0.album) }.values.map { $0.shuffled() })
            }
            result.songs = spread.count > 1 ? interleaved(spread) : spread.first ?? []
        }
        if let relevance, sort == nil || sort == .random, playlistOrder == nil {
            // Stable: equal scores keep the spread above.
            result.songs = result.songs.enumerated()
                .sorted { (relevance[$0.element.id] ?? 0, -$0.offset) > (relevance[$1.element.id] ?? 0, -$1.offset) }
                .map(\.element)
        }
        if let limit, limit > 0 { result.songs = Array(result.songs.prefix(limit)) }
        if query.shuffled == true { result.songs.shuffle() }
        if let minutes = query.minutes, minutes > 0 {
            var left = TimeInterval(minutes * 60)
            result.songs = Array(result.songs.prefix { song in
                defer { left -= song.duration }
                return left > song.duration / 2
            })
        }
        return result
    }

    /// Several queries add up, without repeats.
    func resolve(_ queries: [SongQuery]) -> Resolution {
        var result = Resolution()
        var seen = Set<UUID>()
        var parts: [[Song]] = []
        for query in queries {
            let part = resolve(query)
            result.missing += part.missing
            parts.append(part.songs.filter { seen.insert($0.id).inserted })
        }
        // A query per artist for a mix: spread them, unless asked in order.
        let mixes = queries.count > 1 && queries.allSatisfy { $0.titles == nil && ($0.sort == .random || $0.sort == nil) && $0.playlists == nil }
        result.songs = mixes ? interleaved(parts) : parts.flatMap { $0 }
        // Names the model split into artists or albums are often one title
        // ("Hustle & Grind" read as two artists): try them as a song first.
        if result.songs.isEmpty, !result.missing.isEmpty {
            let names = queries.flatMap { ($0.titles ?? []) + ($0.artists ?? []) + ($0.albums ?? []) }
            for phrase in Set([names.joined(separator: " & "), names.joined(separator: " ")]) where !phrase.isEmpty {
                let retry = resolve(SongQuery(titles: [phrase]))
                if !retry.songs.isEmpty, retry.missing.isEmpty { return retry }
            }
        }
        return result
    }

    /// Spreads each list evenly through the others, keeping its own order:
    /// a big one and a small one alternate without bunching at the end.
    private func interleaved(_ lists: [[Song]]) -> [Song] {
        lists.filter { !$0.isEmpty }
            .enumerated()
            .flatMap { listIndex, list in
                list.enumerated().map { index, song in
                    (song, (Double(index) + 0.5) / Double(list.count), listIndex)
                }
            }
            .sorted { ($0.1, $0.2) < ($1.1, $1.2) }
            .map(\.0)
    }

    private func versionKey(of song: Song) -> String {
        AssistantText.baseTitle(song.title) + "|" + (artistKeys[song.id]?.albumArtist ?? "")
    }

    private func sorted(_ songs: [Song], by sort: SongSort?, period: StatsPeriod?, playlistOrder: [UUID]?) -> [Song] {
        switch sort {
        case .mostPlayed:
            if let range = period?.historyRange {
                let plays = history.plays(in: range)
                return songs.filter { (plays[$0.id] ?? 0) > 0 }
                    .sorted { (plays[$0.id] ?? 0, $0.lastPlayedAt ?? .distantPast) > (plays[$1.id] ?? 0, $1.lastPlayedAt ?? .distantPast) }
            }
            return songs.filter { $0.playCount > 0 }
                .sorted { ($0.playCount, $0.lastPlayedAt ?? .distantPast) > ($1.playCount, $1.lastPlayedAt ?? .distantPast) }
        case .leastPlayed:
            return songs.sorted { ($0.playCount, $0.lastPlayedAt ?? .distantPast) < ($1.playCount, $1.lastPlayedAt ?? .distantPast) }
        case .recentlyPlayed:
            return songs.filter { $0.lastPlayedAt != nil }.sorted { $0.lastPlayedAt! > $1.lastPlayedAt! }
        case .recentlyAdded:
            return songs.sorted { $0.addedAt > $1.addedAt }
        case .neverPlayed:
            return songs.filter { $0.playCount == 0 }.sorted { $0.addedAt > $1.addedAt }
        case .forgotten:
            let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
            return songs.filter { $0.playCount >= AutolistRules.favoritePlays && ($0.lastPlayedAt ?? .distantPast) < cutoff }
                .sorted { $0.playCount > $1.playCount }
        case .random:
            return songs.shuffled()
        case .mostEnergetic:
            return songs.filter { sound[$0.id] != nil }.sorted { sound[$0.id]!.energy > sound[$1.id]!.energy }
        case .longest: return songs.sorted { $0.duration > $1.duration }
        case .shortest: return songs.filter { $0.duration > 0 }.sorted { $0.duration < $1.duration }
        case .calmest:
            return songs.filter { sound[$0.id] != nil }.sorted { sound[$0.id]!.energy < sound[$1.id]!.energy }
        case .newest:
            return songs.sorted { $0.year != $1.year ? $0.year > $1.year : $0.addedAt > $1.addedAt }
        case .oldest:
            return songs.filter { $0.year > 0 }.sorted { $0.year < $1.year } + songs.filter { $0.year == 0 }
        case .title:
            return songs.sorted { lhs, rhs in
                let l = AssistantText.baseTitle(lhs.title), r = AssistantText.baseTitle(rhs.title)
                if l != r { return l.localizedStandardCompare(r) == .orderedAscending }
                let ly = lhs.year > 0 ? lhs.year : .max, ry = rhs.year > 0 ? rhs.year : .max
                if ly != ry { return ly < ry }
                if lhs.title.count != rhs.title.count { return lhs.title.count < rhs.title.count }
                return lhs.addedAt < rhs.addedAt
            }
        case .libraryOrder, nil:
            if let playlistOrder {
                let position = Dictionary(uniqueKeysWithValues: playlistOrder.enumerated().map { ($1, $0) })
                return songs.sorted { (position[$0.id] ?? .max) < (position[$1.id] ?? .max) }
            }
            return songs.sorted { lhs, rhs in
                let l = artistKeys[lhs.id]?.albumArtist ?? "", r = artistKeys[rhs.id]?.albumArtist ?? ""
                if l != r { return l < r }
                if lhs.year != rhs.year { return lhs.year < rhs.year }
                if lhs.album != rhs.album { return lhs.album < rhs.album }
                if lhs.discNumber != rhs.discNumber { return lhs.discNumber < rhs.discNumber }
                if lhs.trackNumber != rhs.trackNumber { return lhs.trackNumber < rhs.trackNumber }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
        }
    }

    // MARK: Autolists

    /// The Autolist rules doing the same as `query`, when there are some.
    func autolistRules(for query: SongQuery, name: String?) -> AutolistRules? {
        guard query.titles == nil, query.versions != true, query.albums == nil, query.playlists == nil, query.excludeArtists == nil,
              query.likeNowPlaying != true, query.nowPlaying != true,
              query.about == nil, query.playedInterval == nil, query.minutes == nil, query.titleWords == nil, query.shuffled != true, query.songMinutesFrom == nil, query.songMinutesTo == nil else { return nil }
        // An Autolist is a mood or a ranking, not both.
        if query.mood != nil, let sort = query.sort, sort != .random { return nil }
        var rules = AutolistRules()
        // Each new one takes the style after the last one's, for variety.
        let styles = CoverStyle.allCases
        if let last = playlists.last(where: { $0.autolist != nil })?.autolist?.style, let index = styles.firstIndex(of: last) {
            rules.style = styles[(index + 1) % styles.count]
        } else {
            rules.style = .waves
        }
        switch query.sort {
        case .mostPlayed: rules.selection = .mostPlayed
        case .leastPlayed: rules.selection = .leastPlayed
        case .recentlyPlayed: rules.selection = .recentlyPlayed
        case .recentlyAdded: rules.selection = .recentlyAdded
        case .neverPlayed: rules.selection = .neverPlayed
        case .forgotten: rules.selection = .forgotten
        case .random where query.mood == .energetic, .mostEnergetic: rules.selection = .energetic
        case .random where query.mood == .calm, .calmest: rules.selection = .calm
        case .random: rules.selection = .random
        case nil where query.mood == .energetic: rules.selection = .energetic
        case nil where query.mood == .calm: rules.selection = .calm
        default: return nil
        }
        // Autolists have no tempo filter, nor a balanced pick.
        if query.bpmFrom != nil || query.bpmTo != nil || query.mood == .balanced { return nil }
        switch query.period {
        case .week: rules.period = .week
        case .month: rules.period = .month
        case .year: rules.period = .year
        default: rules.period = .allTime
        }
        if query.yearFrom != nil || query.yearTo != nil {
            // Whole decades only: 1980–1999 is the 1980s and the 1990s.
            guard let from = query.yearFrom, let to = query.yearTo, from % 10 == 0, to % 10 == 9, to > from else { return nil }
            rules.decades = Array(stride(from: from, through: to, by: 10))
        }
        rules.artists = (query.artists ?? []).flatMap(artistNames(matching:))
        rules.genres = (query.genres ?? []).flatMap(genreNames(matching:))
        if query.artists != nil, rules.artists.isEmpty { return nil }
        if query.genres != nil, rules.genres.isEmpty { return nil }
        rules.requiresLyrics = query.withLyrics == true
        rules.limit = query.limit ?? 50
        rules.refresh = rules.selection == .mostPlayed && rules.period != .allTime ? .daily : .everyTwoDays
        rules.customName = name ?? ""
        return rules
    }

    // MARK: Context

    struct Budget {
        var artists: Int
        var genres: Int
        var playlists: Int
        var top: Int
        var upNext: Int

        static let compact = Budget(artists: 35, genres: 15, playlists: 25, top: 5, upNext: 3)
        static let medium = Budget(artists: 70, genres: 25, playlists: 40, top: 6, upNext: 4)
        static let full = Budget(artists: 220, genres: 60, playlists: 100, top: 10, upNext: 8)

        /// Roasts and recaps: the listening stats get the room the queue and
        /// the playlists would take, as many tops as the full context.
        var talking: Budget {
            Budget(artists: max(artists, 80), genres: genres, playlists: min(playlists, 25), top: 10, upNext: min(upNext, 2))
        }
    }

    /// What the model knows without asking: now, the player, the library
    /// and the listening habits, in a few hundred tokens.
    func context(budget: Budget) -> String {
        var lines: [String] = []
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        lines.append("Now: \(dateFormatter.string(from: Date())).")

        if let song = nowPlaying {
            var line = "Now playing: \(describe(song)), at \(clock(player.currentTime))/\(clock(song.duration)), \(player.isPlaying ? "playing" : "paused")."
            line += " Shuffle \(player.shuffleMode == .on ? "on" : "off"), repeat \(player.repeatMode.rawValue)."
            lines.append(line)
            let upcoming = player.queue.dropFirst(player.currentIndex + 1)
            if !upcoming.isEmpty {
                let shown = upcoming.prefix(budget.upNext).map(label).joined(separator: "; ")
                let more = upcoming.count > budget.upNext ? " (+\(upcoming.count - budget.upNext) more)" : ""
                lines.append("Up next: \(shown)\(more).")
            } else {
                lines.append("Up next: nothing.")
            }
        } else {
            lines.append("Nothing is playing.")
        }

        let artists = Dictionary(grouping: songs, by: LibraryIndex.artistName(for:))
        let years = songs.map(\.year).filter { $0 > 0 }
        var library = "Library: \(songs.count) songs, \(Set(songs.map { "\($0.album)|\(LibraryIndex.artistName(for: $0))" }).count) albums, \(artists.count) artists"
        if let first = years.min(), let last = years.max() { library += ", released \(first)–\(last)" }
        let merges = Dictionary(grouping: ArtistMerges.all, by: \.value).map { main, names in
            "\(main) (also as \(names.map(\.key).sorted().joined(separator: ", ")))"
        }
        if !merges.isEmpty { library += ". Same artist under other names, counted as one: " + merges.sorted().joined(separator: "; ") }
        library += ", \(songs.filter { $0.lrcFilePath != nil }.count) with synced lyrics, \(songs.filter { $0.playCount == 0 }.count) never played."
        lines.append(library)

        let genres = Dictionary(grouping: songs, by: AutolistEngine.genreName(of:))
            .filter { $0.key != Self.unknownGenre }
            .map { ($0.key, $0.value.count) }
            .sorted { $0.1 > $1.1 }
        var genreLine = "Genres (songs): " + genres.prefix(budget.genres).map { "\($0.0) \($0.1)" }.joined(separator: ", ") + (genres.count > budget.genres ? ", …" : "") + "."
        let untagged = songs.filter { AutolistEngine.genreName(of: $0) == Self.unknownGenre }.count
        if untagged > 0 {
            genreLine += " \(untagged) songs (\(Int((Double(untagged) / Double(max(songs.count, 1)) * 100).rounded()))%) have no genre tag in their files, so these counts miss part of the library: never judge or joke about a genre being absent or small, judge artists instead."
        }
        lines.append(genreLine)

        let decades = Dictionary(grouping: years, by: { $0 / 10 * 10 }).map { ($0.key, $0.value.count) }.sorted { $0.0 < $1.0 }
        if !decades.isEmpty {
            lines.append("Whole library by decade (songs): " + decades.map { "\($0.0)s \($0.1)" }.joined(separator: ", ") + ".")
        }

        let rankedArtists = artists
            .map { name, songs in (name, songs.count, songs.reduce(0) { $0 + $1.playCount }) }
            .sorted { ($0.1 + $0.2) > ($1.1 + $1.2) }
        lines.append("Artists (songs/plays), biggest first: " + rankedArtists.prefix(budget.artists).map { "\($0.0) \($0.1)/\($0.2)" }.joined(separator: ", ") + (rankedArtists.count > budget.artists ? ", … (others exist too)" : "") + ".")

        if playlists.isEmpty {
            lines.append("Playlists: none.")
        } else {
            let shown = playlists.prefix(budget.playlists).map { playlist in
                let kind = playlist.autolist.map { " auto: \($0.selection.title)\($0.caption.isEmpty ? "" : " · \($0.caption)")" } ?? ""
                return "\(playlist.name) (\(playlist.songCount)\(kind))"
            }
            lines.append("Playlists: " + shown.joined(separator: ", ") + (playlists.count > budget.playlists ? ", …" : "") + ".")
        }

        if let soundLine = soundLine(top: budget.top) { lines.append(soundLine) }
        lines.append(contentsOf: statsLines(top: budget.top))
        if let workoutLine = workoutLine(top: budget.top) { lines.append(workoutLine) }
        let summarized = LyricsSummaries.shared.summarizedCount(in: songs)
        if summarized > 0 {
            lines.append("Lyrics summaries: \(summarized) songs have a one-line summary of what their lyrics are about (lookup themes).")
        }
        return lines.joined(separator: "\n")
    }

    /// What the user plays while exercising (workouts from Apple Health).
    private func workoutLine(top: Int) -> String? {
        guard WorkoutListening.isEnabled else { return nil }
        let plays = WorkoutListening.plays(in: ListeningStatsService.shared.entries(in: .allTime), sessions: WorkoutListening.storedSessions())
        guard !plays.isEmpty else { return nil }
        let workouts = Set(plays.map(\.session.start)).count
        let byActivity = Dictionary(grouping: plays) { $0.session.activityName }
            .map { ($0.key, $0.value.count) }
            .sorted { $0.1 > $1.1 }
            .map { "\($0.0) \($0.1)" }
        let songs = Dictionary(grouping: plays) { $0.entry.songID }
            .sorted { $0.value.count > $1.value.count }
            .prefix(max(top, 5))
            .map { "\($0.value[0].entry.title) – \($0.value[0].entry.artist) (\($0.value.count))" }
        let artists = Dictionary(grouping: plays) { ListeningStatsService.shared.artist(for: $0.entry) }
            .sorted { $0.value.count > $1.value.count }
            .prefix(5)
            .map { "\($0.key) (\($0.value.count))" }
        return "During workouts (Apple Health, \(workouts) workouts, \(plays.count) plays; by kind: \(byActivity.joined(separator: ", "))). Most played then: \(songs.joined(separator: "; ")). Artists: \(artists.joined(separator: ", ")). The Workout autolist holds these."

    }

    /// What the audio analysis found: for moods, tempos and roasts.
    private func soundLine(top: Int) -> String? {
        let measured = songs.compactMap { song in sound[song.id].map { (song, $0) } }
        guard measured.count >= 5 else { return nil }
        let share = { (mood: SoundProfile.Mood) in Int((Double(measured.filter { $0.1.mood == mood }.count) / Double(measured.count) * 100).rounded()) }
        let beats = measured.map(\.1.bpm).filter { $0 > 0 }.sorted()
        let byEnergy = measured.sorted { $0.1.energy > $1.1.energy }
        var line = "Sound (measured from the audio of \(measured.count) songs; songs can be picked by mood and bpm): \(share(.energetic))% energetic, \(share(.balanced))% balanced, \(share(.calm))% calm"
        if !beats.isEmpty { line += ", typical tempo \(Int(beats[beats.count / 2].rounded())) BPM" }
        line += ". Most energetic: " + byEnergy.prefix(top).map { label($0.0) }.joined(separator: ", ")
        line += ". Calmest: " + byEnergy.suffix(top).reversed().map { label($0.0) }.joined(separator: ", ") + "."
        return line
    }

    private func statsLines(top: Int) -> [String] {
        var lines: [String] = []
        let stats = ListeningStatsService.shared
        if !stats.isEnabled {
            lines.append("Listening history: recording is off.")
        }
        for (range, label) in [(ListeningStatsTimeRange.week, "Last 7 days"), (.month, "Last 30 days")] {
            let aggregate = stats.aggregate(for: range)
            guard aggregate.totalSongsPlayed > 0 else {
                lines.append("\(label): no plays.")
                continue
            }
            var line = "\(label): \(aggregate.totalSongsPlayed) plays, \(duration(aggregate.totalListeningTime)), \(aggregate.uniqueArtists) artists."
            line += " Top artists: " + aggregate.topArtists.prefix(top).map { "\($0.name) \($0.count)" }.joined(separator: ", ") + "."
            line += " Top songs: " + aggregate.topSongs.prefix(top).map { "\(self.label($0.title, $0.artist, id: $0.songID)) \($0.count)" }.joined(separator: ", ") + "."
            lines.append(line)
        }

        let played = songs.filter { $0.playCount > 0 }
        if !played.isEmpty {
            let topSongs = played.sorted { $0.playCount > $1.playCount }.prefix(top)
                .map { "\(label($0)) \($0.playCount)" }
            let artistPlays = Dictionary(grouping: played, by: LibraryIndex.artistName(for:))
                .map { ($0.key, $0.value.reduce(0) { $0 + $1.playCount }) }
                .sorted { $0.1 > $1.1 }
                .prefix(top)
                .map { "\($0.0) \($0.1)" }
            let genrePlays = Dictionary(grouping: played, by: AutolistEngine.genreName(of:))
                .filter { $0.key != Self.unknownGenre }
                .map { ($0.key, $0.value.reduce(0) { $0 + $1.playCount }) }
                .sorted { $0.1 > $1.1 }
                .prefix(top)
                .map { "\($0.0) \($0.1)" }
            lines.append("All time (play counts): top songs: \(topSongs.joined(separator: ", ")). Top artists: \(artistPlays.joined(separator: ", ")). Top genres (tagged songs only): \(genrePlays.joined(separator: ", ")).")
        }

        let year = stats.aggregate(for: .year)
        if year.totalSongsPlayed > 20 {
            let weekdays = Calendar(identifier: .gregorian).weekdaySymbols
            var habits = "Habits (12 months): \(duration(year.totalListeningTime)) listened"
            if let hour = year.hourlyDistribution.max(by: { $0.value < $1.value })?.key { habits += ", peak hour \(hour)h" }
            if let day = year.dailyDistribution.max(by: { $0.value < $1.value })?.key, weekdays.indices.contains(day - 1) {
                habits += ", busiest day \(weekdays[day - 1])"
            }
            let night = (0..<5).reduce(0) { $0 + (year.hourlyDistribution[$1] ?? 0) }
            habits += ", \(Int((Double(night) / Double(year.totalSongsPlayed) * 100).rounded()))% of plays between midnight and 5am."
            lines.append(habits)
        }
        let recent = songs.filter { $0.addedAt > Date().addingTimeInterval(-30 * 24 * 3600) }.count
        lines.append("Added in the last 30 days: \(recent) songs.")
        return lines
    }

    /// A question's answer, counted on the library: what the parser read
    /// (artists, genres, albums, years, a playlist, never played) narrows the
    /// songs, the question's shape ranks them. The small model only picks
    /// that shape: adding up a library is beyond it. Plays are those of the
    /// period asked, if any.
    func answer(_ question: LibraryQuestion, filter libraryFilter: LibraryFilter, skip: Int = 0, period: StatsPeriod?, french: Bool) -> LibraryAnswer? {
        guard question.lookFor != .nothing else { return nil }
        var filter = libraryFilter.songs
        filter.sort = .title
        let resolution = resolve(filter)
        var pool = resolution.songs
        let neverPlayed = libraryFilter.neverPlayed
        if neverPlayed { pool = pool.filter { $0.playCount == 0 } }

        // Plays of the period asked, from the listening history. Release
        // years and decades aren't about when they were played.
        let dates = filter.playedInterval
        let range = dates != nil || question.lookFor == .years || question.lookFor == .decades ? nil : period?.historyRange
        var periodPlays: [UUID: Int] = [:]
        if let dates {
            periodPlays = history.plays(in: dates)
        } else if let range {
            for entry in ListeningStatsService.shared.entries(in: range) { periodPlays[entry.songID, default: 0] += 1 }
        }
        func plays(_ song: Song) -> Int { range == nil && dates == nil ? song.playCount : periodPlays[song.id] ?? 0 }
        func plays(_ songs: [Song]) -> Int { songs.reduce(0) { $0 + plays($1) } }
        func duration(_ songs: [Song]) -> TimeInterval { songs.reduce(0) { $0 + $1.duration } }

        // Words, in the language of the question.
        let colon = french ? "\u{00A0}:" : ":"
        func count(_ value: Int, _ one: String, _ many: String) -> String { "\(value) \(value == 1 ? one : many)" }
        func songsText(_ value: Int) -> String { french ? count(value, "son", "sons") : count(value, "song", "songs") }
        func playsText(_ value: Int) -> String { french ? count(value, "écoute", "écoutes") : count(value, "play", "plays") }
        func albumsText(_ value: Int) -> String { count(value, "album", "albums") }
        func artistsText(_ value: Int) -> String { french ? count(value, "artiste", "artistes") : count(value, "artist", "artists") }
        func hours(_ seconds: TimeInterval) -> String {
            let minutes = Int(seconds / 60)
            return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(String(format: "%02d", minutes % 60))"
        }
        func length(_ seconds: TimeInterval) -> String { "\(Int(seconds) / 60):\(String(format: "%02d", Int(seconds) % 60))" }
        func list(_ names: [String]) -> String { names.joined(separator: french ? " ou " : " or ") }

        // What the songs are, as the answer says it.
        var scope: [String] = []
        if let titles = filter.titles?.nonEmpty { scope.append("“\(list(titles))”") }
        if filter.nowPlaying == true { scope.append(french ? "le son en cours" : "the song playing now") }
        if let artists = filter.artists?.nonEmpty { scope.append((french ? "de " : "by ") + list(artists)) }
        if let excluded = filter.excludeArtists?.nonEmpty { scope.append((french ? "sauf " : "except ") + list(excluded)) }
        if let albums = filter.albums?.nonEmpty { scope.append((french ? "de l'album " : "from the album ") + list(albums)) }
        if let genres = filter.genres?.nonEmpty { scope.append((french ? "en " : "in ") + list(genres)) }
        if let playlist = filter.playlists?.first { scope.append((french ? "de la playlist " : "from the playlist ") + playlist) }
        switch (filter.yearFrom, filter.yearTo) {
        case let (from?, to?) where from == to: scope.append((french ? "sortis en " : "released in ") + String(from))
        case let (from?, to?): scope.append(french ? "sortis de \(from) à \(to)" : "released from \(from) to \(to)")
        case let (from?, nil): scope.append((french ? "sortis depuis " : "released since ") + String(from))
        case let (nil, to?): scope.append((french ? "sortis jusqu'en " : "released up to ") + String(to))
        default: break
        }
        if neverPlayed { scope.append(french ? "jamais écoutés" : "never played") }
        if dates != nil { scope.append((french ? "écoutés du " : "played from ") + filter.playedText(french: french)) }
        var name = scope.isEmpty
            ? (french ? "Toute sa bibliothèque" : "Their whole library")
            : (french ? "Ses sons " : "Their songs ") + scope.joined(separator: ", ")
        // The same, said to them: over a list the model left without a word.
        let yours = scope.isEmpty
            ? (french ? "Toute ta bibliothèque" : "Your whole library")
            : (french ? "Tes sons " : "Your songs ") + scope.joined(separator: ", ")
        if range != nil, let period {
            let span = switch period {
            case .week: french ? " (écoutes des 7 derniers jours)" : " (plays of the last 7 days)"
            case .month: french ? " (écoutes des 30 derniers jours)" : " (plays of the last 30 days)"
            default: french ? " (écoutes des 12 derniers mois)" : " (plays of the last 12 months)"
            }
            name += span
        }
        var facts: [String] = []
        if !resolution.missing.isEmpty {
            facts.append((french ? "Introuvable dans sa bibliothèque" : "Not in their library") + colon + " " + resolution.missing.joined(separator: ", ") + ".")
        }
        guard !pool.isEmpty else {
            facts.append(name + colon + (french ? " aucun son." : " no songs."))
            return LibraryAnswer(facts: facts.joined(separator: "\n"), list: "", intro: yours + colon + (french ? " aucun son." : " no songs."))
        }
        var total = name + colon + " " + songsText(pool.count) + (french ? " de " : " by ") + artistsText(Set(pool.map(LibraryIndex.artistName(for:))).count)
            + (french ? " sur " : " on ") + albumsText(Set(pool.map { "\($0.album)|\(LibraryIndex.artistName(for: $0))" }).count) + ", "
            + (neverPlayed ? "" : playsText(plays(pool)) + (french ? " en tout, " : " in all, ")) + hours(duration(pool)) + (french ? " de musique" : " of music")
        if range != nil {
            total += french ? ", dont \(songsText(pool.filter { plays($0) > 0 }.count)) écoutés sur la période" : ", \(songsText(pool.filter { plays($0) > 0 }.count)) of them played in that period"
        }
        facts.append(total + ".")

        var lookFor = question.lookFor
        var order = question.order
        if order == .mostAlbums, lookFor == .albums { lookFor = .artists }
        let limit = min(max(question.limit, 1), 20)
        let orderName = switch order {
        case .mostPlayed: french ? "les plus écoutés d'abord" : "most played first"
        case .leastPlayed: french ? "les moins écoutés d'abord" : "least played first"
        case .mostSongs: french ? "le plus de sons d'abord" : "most songs first"
        case .fewestSongs: french ? "le moins de sons d'abord" : "fewest songs first"
        case .mostAlbums: french ? "le plus d'albums d'abord" : "most albums first"
        case .longest: french ? "les plus longs d'abord" : "longest first"
        case .shortest: french ? "les plus courts d'abord" : "shortest first"
        case .newestRelease: french ? "les plus récents d'abord" : "newest first"
        case .oldestRelease: french ? "les plus anciens d'abord" : "oldest first"
        case .lastAdded: french ? "les derniers ajoutés d'abord" : "last added first"
        case .firstAdded: french ? "les premiers ajoutés d'abord" : "first added first"
        }
        var lines: [String] = []
        // What "play it", "make it a playlist" would then mean.
        var shownSongs = libraryFilter.songs
        shownSongs.limit = limit
        shownSongs.sort = switch order {
        case .leastPlayed: .leastPlayed
        case .newestRelease: .newest
        case .oldestRelease: .oldest
        case .lastAdded: .recentlyAdded
        default: .mostPlayed
        }
        switch lookFor {
        case .count, .nothing:
            shownSongs.limit = nil
            return LibraryAnswer(facts: facts.joined(separator: "\n"), list: "", intro: "**\(yours)**" + total.dropFirst(name.count) + ".", songs: libraryFilter.namesNothing ? nil : shownSongs)
        case .songs:
            if order == .mostSongs || order == .mostAlbums { order = .mostPlayed }
            if order == .fewestSongs { order = .leastPlayed }
            var songs = pool
            if order == .oldestRelease { songs = songs.filter { $0.year > 0 } }
            let value: (Song) -> Double = switch order {
            case .longest, .shortest: { $0.duration }
            case .newestRelease, .oldestRelease: { Double($0.year) }
            case .lastAdded, .firstAdded: { $0.addedAt.timeIntervalSinceReferenceDate }
            default: { Double(plays($0)) }
            }
            let highestFirst = [.mostPlayed, .longest, .newestRelease, .lastAdded].contains(order)
            defer { if let only = Array(songs.dropFirst(skip).prefix(limit)).first, limit == 1 { shownSongs = SongQuery(titles: [only.title], artists: [LibraryIndex.artistName(for: only)]) } }
            songs.sort { value($0) != value($1) ? (highestFirst ? value($0) > value($1) : value($0) < value($1)) : $0.title < $1.title }
            lines = songs.dropFirst(skip).prefix(limit).map { song in
                var details = [playsText(plays(song))]
                if order == .longest || order == .shortest { details.append(length(song.duration)) }
                if order == .lastAdded || order == .firstAdded {
                    details.append((french ? "ajouté le " : "added on ") + song.addedAt.formatted(.dateTime.day().month(.wide).year().locale(Locale(identifier: french ? "fr_FR" : "en_US"))))
                }
                let album = song.album.isEmpty ? "" : song.album + (song.year > 0 ? ", " : "")
                let where_ = album.isEmpty && song.year <= 0 ? "" : " (\(album)\(song.year > 0 ? String(song.year) : ""))"
                return "**\(song.title)**, \(LibraryIndex.artistName(for: song))\(where_)\(colon) " + details.joined(separator: ", ")
            }
        case .albums, .artists, .genres, .years, .decades:
            if lookFor == .years || lookFor == .decades, ![.mostPlayed, .leastPlayed, .fewestSongs].contains(order) { order = .mostSongs }
            let key: (Song) -> String? = switch lookFor {
            case .albums: { $0.album.isEmpty ? nil : "\($0.album)|\(LibraryIndex.artistName(for: $0))" }
            case .artists: { LibraryIndex.artistName(for: $0) }
            case .genres: { song in
                let genre = AutolistEngine.genreName(of: song)
                return genre == Self.unknownGenre ? nil : genre
            }
            case .years: { $0.year > 0 ? String($0.year) : nil }
            default: { $0.year > 0 ? String($0.year / 10 * 10) : nil }
            }
            let value: ([Song]) -> Double = switch order {
            case .mostPlayed, .leastPlayed: { Double(plays($0)) }
            case .mostAlbums: { Double(Set($0.map(\.album)).count) }
            case .longest, .shortest: { duration($0) }
            case .newestRelease: { Double($0.map(\.year).max() ?? 0) }
            case .oldestRelease: { Double($0.map(\.year).filter { $0 > 0 }.min() ?? 9999) }
            case .lastAdded: { $0.map(\.addedAt.timeIntervalSinceReferenceDate).max() ?? 0 }
            case .firstAdded: { $0.map(\.addedAt.timeIntervalSinceReferenceDate).min() ?? 0 }
            default: { Double($0.count) }
            }
            let highestFirst = [.mostPlayed, .mostSongs, .mostAlbums, .longest, .newestRelease, .lastAdded].contains(order)
            var groups: [(key: String, songs: [Song])] = Dictionary(grouping: pool.compactMap { song in key(song).map { ($0, song) } }, by: \.0)
                .map { ($0.key, $0.value.map(\.1)) }
            groups.sort { value($0.songs) != value($1.songs) ? (highestFirst ? value($0.songs) > value($1.songs) : value($0.songs) < value($1.songs)) : $0.key < $1.key }
            shownSongs.limit = nil
            if let top = groups.dropFirst(skip).first {
                if lookFor == .artists { shownSongs.artists = groups.dropFirst(skip).prefix(limit).map(\.key) }
                if lookFor == .albums { shownSongs.albums = [top.songs[0].album]; shownSongs.sort = nil }
            }
            let kind = switch lookFor {
            case .albums: french ? "albums" : "albums"
            case .artists: french ? "artistes" : "artists"
            case .genres: "genres"
            case .years: french ? "années" : "years"
            default: french ? "décennies" : "decades"
            }
            facts.append("\(groups.count) \(kind)" + (french ? " en tout." : " in all."))
            lines = groups.dropFirst(skip).prefix(limit).map { group in
                let label = switch lookFor {
                case .albums: "**\(group.songs[0].album)**, \(LibraryIndex.artistName(for: group.songs[0]))"
                case .decades: french ? "**Années \(group.key)**" : "**\(group.key)s**"
                default: "**\(group.key)**"
                }
                var details = [songsText(group.songs.count), playsText(plays(group.songs))]
                if order == .mostAlbums { details.insert(albumsText(Set(group.songs.map(\.album)).count), at: 0) }
                if order == .longest || order == .shortest { details.append(hours(duration(group.songs))) }
                if order == .newestRelease || order == .oldestRelease, let year = group.songs.map(\.year).filter({ $0 > 0 }).max() {
                    details.append((french ? "sorti en " : "released in ") + String(year))
                }
                return label + colon + " " + details.joined(separator: ", ")
            }
        }
        guard !lines.isEmpty else {
            if skip > 0 {
                let end = french ? "Le classement s'arrête là, il n'y a rien après la place \(skip)." : "That's the whole ranking: there's nothing after place \(skip)."
                facts.append(end)
                return LibraryAnswer(facts: facts.joined(separator: "\n"), list: "", intro: end)
            }
            return LibraryAnswer(facts: facts.joined(separator: "\n"), list: "")
        }
        let numbered = lines.enumerated().map { "\($0.offset + skip + 1). \($0.element)" }.joined(separator: "\n")
        if skip > 0 {
            facts.append((french ? "Suite du classement, \(orderName), places \(skip + 1) à \(skip + lines.count)" : "Rest of the ranking, \(orderName), places \(skip + 1) to \(skip + lines.count)") + colon + "\n" + numbered)
            if lines.count == 1 { return LibraryAnswer(facts: facts.joined(separator: "\n"), list: "", shown: 1, intro: "\(skip + 1). " + lines[0], songs: shownSongs) }
            let intro = french ? "Voici la suite, places \(skip + 1) à \(skip + lines.count)\u{00A0}:" : "Here's the rest, places \(skip + 1) to \(skip + lines.count):"
            return LibraryAnswer(facts: facts.joined(separator: "\n"), list: numbered, shown: lines.count, intro: intro, songs: shownSongs)
        }
        let by: String? = switch lookFor {
        case .albums: french ? "par album" : "by album"
        case .artists: french ? "par artiste" : "by artist"
        case .genres: french ? "par genre" : "by genre"
        case .years: french ? "par année" : "by year"
        case .decades: french ? "par décennie" : "by decade"
        default: nil
        }
        let headline = ([yours] + [by].compactMap { $0 } + [orderName]).joined(separator: ", ") + colon
        if lines.count == 1 {
            facts.append((french ? "Réponse (\(orderName))" : "Answer (\(orderName))") + colon + " " + lines[0])
            return LibraryAnswer(facts: facts.joined(separator: "\n"), list: "", shown: 1, intro: lines[0] + ".", songs: shownSongs)
        }
        facts.append((french ? "Classement, \(orderName)" : "Ranking, \(orderName)") + colon + "\n" + numbered)
        return LibraryAnswer(facts: facts.joined(separator: "\n"), list: numbered, shown: lines.count, intro: headline, headline: headline, songs: shownSongs)
    }

    // MARK: Listening dates

    /// What was played between two dates, counted and worded by the app: the
    /// small model tells these wrong.
    func listened(_ dates: ListeningDates, filter: SongQuery, french: Bool) -> (text: String, songs: SongQuery, hours: Double) {
        var query = SongQuery(sort: .mostPlayed)
        query.artists = filter.artists
        query.genres = filter.genres
        query.playedFrom = SongQuery.day(dates.from)
        query.playedTo = SongQuery.day(dates.to)
        query.limit = 25
        let locale = Locale(identifier: french ? "fr_FR" : "en_US")
        let colon = french ? "\u{00A0}:" : ":"
        let all = ListeningStatsService.shared.allEntries()
        var entries = query.playedInterval.map { interval in all.filter { interval.contains($0.timestamp) } } ?? []
        if filter.artists != nil || filter.genres != nil {
            let kept = Set(resolve(SongQuery(artists: filter.artists, genres: filter.genres)).songs.map(\.id))
            entries = entries.filter { kept.contains($0.songID) }
        }
        let title = dates.title.prefix(1).uppercased() + dates.title.dropFirst()
        guard !entries.isEmpty else {
            var text = french ? "**\(title)**\(colon) aucune écoute enregistrée." : "**\(title)**\(colon) no plays on record."
            if let first = all.map(\.timestamp).min(), let end = query.playedInterval?.end, end < first {
                let since = first.formatted(.dateTime.day().month(.wide).year().locale(locale))
                text += french ? " Ton historique commence le \(since)." : " Your history starts on \(since)."
            }
            return (text, query, 0)
        }
        let seconds = entries.reduce(0) { $0 + $1.durationPlayed }
        let minutes = Int(seconds / 60)
        let length = minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(String(format: "%02d", minutes % 60))"
        func plays(_ count: Int) -> String { french ? "\(count) écoute\(count > 1 ? "s" : "")" : "\(count) play\(count == 1 ? "" : "s")" }
        var text = "**\(title)**\(colon) **\(plays(entries.count))**, **\(length)**" + (french ? " de musique." : " of music.")
        let artists = Dictionary(grouping: entries, by: \.artist).sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }
        if artists.count > 1, let top = artists.first {
            text += french ? " Surtout **\(top.key)** (\(plays(top.value.count)))." : " Mostly **\(top.key)** (\(plays(top.value.count)))."
        }
        let songs = Dictionary(grouping: entries, by: \.songID).values.sorted { ($0.count, $1[0].title) > ($1.count, $0[0].title) }
        text += "\n\n" + songs.prefix(8).enumerated().map { "\($0.offset + 1). **\($0.element[0].title)**, \($0.element[0].artist)\(colon) \(plays($0.element.count))" }.joined(separator: "\n")
        if songs.count > 8 { text += french ? "\n\nEt \(songs.count - 8) autre\(songs.count == 9 ? "" : "s") son\(songs.count == 9 ? "" : "s")." : "\n\nAnd \(songs.count - 8) other song\(songs.count == 9 ? "" : "s")." }
        return (text, query, seconds / 3600)
    }

    /// Songs described with nothing to do with them: how many, and the first.
    func shown(_ queries: [SongQuery], title: String?, french: Bool) -> String {
        let resolution = resolve(queries)
        guard !resolution.songs.isEmpty else {
            return french ? "Rien trouvé dans ta bibliothèque." : "Nothing found in your library."
        }
        let sort = queries.first?.sort
        var pool = resolution.songs.count
        // The cut of a ranking isn't how many there are.
        if queries.count == 1, var query = queries.first, query.limit == nil, query.minutes == nil, query.about == nil {
            query.limit = 5000
            pool = resolve(query).songs.count
        }
        let plays = queries.first?.playedInterval.map { history.plays(in: $0) }
        let counts = sort == .mostPlayed || sort == .leastPlayed
        let lines = resolution.songs.prefix(10).enumerated().map { index, song in
            let count = plays?[song.id] ?? song.playCount
            return "\(index + 1). **\(song.title)**, \(LibraryIndex.artistName(for: song))" + (counts ? (french ? "\u{00A0}: \(count) écoute\(count > 1 ? "s" : "")" : ": \(count) play\(count == 1 ? "" : "s")") : "")
        }
        let name = AssistantFollowUp.autoName(queries, title: title).map { " · \($0)" } ?? ""
        var text = "**\(pool) \(french ? "son" : "song")\(pool > 1 ? "s" : "")**\(name)\n\n" + lines.joined(separator: "\n")
        if pool > lines.count { text += french ? "\n\nEt \(pool - lines.count) autre\(pool - lines.count == 1 ? "" : "s")." : "\n\nAnd \(pool - lines.count) more." }
        return text
    }

    /// The one song a message names, wherever its title is ("quand est-ce que
    /// j'ai écouté Papaoutai").
    func songNamed(in message: String) -> SongQuery? {
        let text = AssistantText.normalize(message)
        let found = songs.filter { song in
            let title = AssistantText.baseTitle(song.title)
            return title.count >= 5 && AssistantText.containsWords(text, title)
        }
        guard let longest = found.map({ AssistantText.baseTitle($0.title).count }).max(),
              let song = found.filter({ AssistantText.baseTitle($0.title).count == longest }).max(by: { $0.playCount < $1.playCount }) else { return nil }
        // A common word is no title unless it's most of the message.
        guard longest * (longest >= 8 ? 8 : 5) >= text.count else { return nil }
        return SongQuery(titles: [song.title], artists: [LibraryIndex.artistName(for: song)])
    }

    /// Artists side by side, by plays.
    func compared(_ artists: [String], french: Bool) -> String {
        let ranked = artists.map { artist in
            let songs = resolve(SongQuery(artists: [artist])).songs
            return (artist, songs.count, songs.reduce(0) { $0 + $1.playCount })
        }.sorted { $0.2 > $1.2 }
        let lines = ranked.map { french ? "- **\($0.0)**\u{00A0}: \($0.2) écoutes, \($0.1) son\($0.1 > 1 ? "s" : "")" : "- **\($0.0)**: \($0.2) plays, \($0.1) song\($0.1 == 1 ? "" : "s")" }
        let winner = ranked[0].2 == ranked[1].2 ? (french ? "Égalité parfaite sur tes écoutes\u{00A0}!" : "A perfect tie by your plays!")
            : french ? "Pour tes oreilles, c’est **\(ranked[0].0)**, sans débat\u{00A0}:" : "By your own ears, it’s **\(ranked[0].0)**, no contest:"
        return winner + "\n\n" + lines.joined(separator: "\n")
    }

    // MARK: Lookups

    func run(_ lookup: AssistantLookup) async -> String {
        switch lookup.type {
        case .songs:
            let resolution = resolve(lookup.songs ?? SongQuery())
            var text = "Songs found: \(resolution.songs.count)."
            if !resolution.missing.isEmpty { text += " Not found: \(resolution.missing.joined(separator: ", "))." }
            let shown = resolution.songs.prefix(40).map { "- \(describe($0)), \($0.playCount) plays" }
            return ([text] + shown + (resolution.songs.count > 40 ? ["- …"] : [])).joined(separator: "\n")
        case .albums:
            let resolution = resolve(lookup.songs ?? SongQuery())
            let albums = Dictionary(grouping: resolution.songs) { "\($0.album)|\(LibraryIndex.artistName(for: $0))" }
                .values
                .map { songs in (songs[0], songs.count, songs.reduce(0) { $0 + $1.playCount }) }
                .sorted { $0.0.year < $1.0.year }
            let shown = albums.prefix(40).map { "- \($0.0.album) — \(LibraryIndex.artistName(for: $0.0)) (\($0.0.year > 0 ? String($0.0.year) : "year unknown")), \($0.1) songs, \($0.2) plays" }
            return (["Albums found: \(albums.count)."] + shown).joined(separator: "\n")
        case .stats:
            return stats(for: lookup)
        case .history:
            let formatter = DateFormatter()
            formatter.dateFormat = "EEE d MMM HH:mm"
            formatter.locale = Locale(identifier: "en_US_POSIX")
            let entries = ListeningStatsService.shared.allEntries().suffix(40).reversed()
            guard !entries.isEmpty else { return "No listening history." }
            return (["Last plays, newest first:"] + entries.map { "- \(formatter.string(from: $0.timestamp)): \(label($0.title, $0.artist, id: $0.songID))" }).joined(separator: "\n")
        case .queue:
            let upcoming = player.queue.dropFirst(player.currentIndex + 1)
            guard !upcoming.isEmpty else { return "The queue is empty after the current song." }
            return (["Up next (\(upcoming.count)):"] + upcoming.prefix(50).enumerated().map { "\($0.offset + 1). \(label($0.element))" }).joined(separator: "\n")
        case .lyrics:
            return await searchLyrics(lookup.text ?? "")
        case .songLyrics:
            return songLyrics(lookup.songs ?? SongQuery(nowPlaying: true))
        case .themes:
            return themes()
        case .subject:
            var words = lookup.songs?.about ?? []
            if words.isEmpty, let text = lookup.text { words = text.components(separatedBy: CharacterSet(charactersIn: ",;")) }
            return subjectCandidates(words.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
    }

    /// The words of a subject a song mentions: in its title, its lyrics (as
    /// Search finds them, with the line) or what its lyrics are about.
    func subjectMatches(of song: Song, _ subjects: [String]) -> [(word: String, line: String?)] {
        subjects.compactMap { subject in
            if let line = lyricsLines(of: song, saying: subject).first { return (subject, line) }
            return titleOrSummary(of: song, says: subject) ? (subject, nil) : nil
        }
    }

    /// The songs the on-device model read as really being about a subject,
    /// by its words: a query with these words keeps only them.
    static var readSubjects: [String: Set<UUID>] = [:]

    static func subjectKey(_ words: [String]) -> String {
        words.map(AssistantText.normalize).joined(separator: "|")
    }

    /// The songs a subject query finds, closest first, each with up to two
    /// lines that say its words (else its lyrics summary), for a model to
    /// read.
    func subjectEvidence(for query: SongQuery) -> [(song: Song, text: String)] {
        let words = query.about ?? []
        if let language = Self.language(in: words) {
            guard !Self.asksWholeSongs(words) else { return [] }
            return resolve(query).songs.map { song in
                (song, LyricsTextIndex.shared.foreignLines(for: song, in: language).prefix(2).joined(separator: " / "))
            }
        }
        return resolve(query).songs.map { song in
            var lines: [String] = []
            for word in words where lines.count < 2 {
                if let line = lyricsLines(of: song, saying: word).first, !lines.contains(line) { lines.append(line) }
            }
            if lines.isEmpty, let summary = LyricsSummaries.shared.summary(for: song.id) { lines.append(LyricsSummaries.plain(summary)) }
            return (song, lines.joined(separator: " / "))
        }
    }

    /// Lines where the word stands whole: "war" isn't in "toward", "boom"
    /// isn't in "boomer".
    /// The language a subject names ("French expressions", "en espagnol").
    nonisolated static func language(in subjects: [String]) -> NLLanguage? {
        let names: [(NLLanguage, [String])] = [
            (.french, ["french", "francais", "francaise", "francaises"]),
            (.spanish, ["spanish", "espagnol", "espagnole"]),
            (.german, ["german", "allemand", "allemande"]),
            (.italian, ["italian", "italien", "italienne"]),
            (.japanese, ["japanese", "japonais", "japonaise"]),
            (.portuguese, ["portuguese", "portugais"]),
            (.english, ["english", "anglais", "anglaise"]),
        ]
        let words = Set(subjects.prefix(2).flatMap { AssistantText.normalize($0).split(separator: " ").map(String.init) })
        guard words.contains(where: { ["expression", "expressions", "word", "words", "mot", "mots", "line", "lines", "phrase", "phrases", "language", "langue", "lyrics", "paroles", "sung", "chante", "en", "in", "song", "songs", "music", "tracks"].contains($0) }) || words.count == 1 else { return nil }
        return names.first { !words.isDisjoint(with: $0.1) }?.0
    }

    /// "En français", "French songs": the whole song is in that language,
    /// where "French words" are a few lines of it.
    nonisolated static func asksWholeSongs(_ subjects: [String]) -> Bool {
        guard language(in: subjects) != nil else { return false }
        let words = Set(subjects.prefix(2).flatMap { AssistantText.normalize($0).split(separator: " ").map(String.init) })
        return words.isDisjoint(with: ["expression", "expressions", "word", "words", "mot", "mots", "line", "lines", "ligne", "lignes", "phrase", "phrases", "passage", "passages", "bout", "bouts", "bit", "bits", "part", "parts"])
    }

    private func lyricsLines(of song: Song, saying word: String) -> [String] {
        LyricsTextIndex.shared.wholeWordLines(for: song, word: AssistantText.normalize(word))
    }

    private func titleOrSummary(of song: Song, says word: String) -> Bool {
        let matcher = LyricsTextIndex.WholeWord(word)
        if matcher.isIn(text: song.title) { return true }
        return LyricsSummaries.shared.summary(for: song.id).map { matcher.isIn(text: LyricsSummaries.plain($0)) } ?? false
    }

    /// How closely each song is about the subject, the first word being the
    /// subject itself; songs that aren't, left out. A title that says one of
    /// the words counts most, and so does a lyrics summary that names the
    /// subject itself. A word sung in a large share of all the lyrics (love,
    /// night, fire) says little and only counts in titles and summaries.
    private func subjectScores(of pool: [Song], _ words: [String]) -> [UUID: Int] {
        let ceiling = max(20, songs.filter { $0.lrcFilePath != nil }.count / 10)
        var scores: [UUID: Int] = [:]
        for (index, word) in words.enumerated() {
            guard !AssistantText.normalize(word).isEmpty else { continue }
            let matcher = LyricsTextIndex.WholeWord(word)
            var sung: [UUID: Int] = [:]
            for song in pool {
                if matcher.isIn(text: song.title) {
                    scores[song.id, default: 0] += 4
                } else if let summary = LyricsSummaries.shared.summary(for: song.id), matcher.isIn(text: LyricsSummaries.plain(summary)) {
                    // "Rupture" for explosions is a breakup in a summary.
                    scores[song.id, default: 0] += index == 0 ? 4 : 1
                }
                let lines = lyricsLines(of: song, saying: word).count
                if lines > 0 { sung[song.id] = min(lines, 3) }
            }
            guard sung.count <= ceiling else { continue }
            // The subject itself said outranks the words around it.
            for (id, lines) in sung { scores[id, default: 0] += (1 + lines) * (index == 0 ? 2 : 1) }
        }
        return scores.filter { $0.value >= 2 }
    }

    /// Every song that mentions the subject or its lexical field, with the
    /// evidence, for the model to keep only those truly about it.
    func subjectCandidates(_ subjects: [String], limit: Int = 120) -> String {
        guard !subjects.isEmpty else { return "No words given to look for." }
        let found = songs.compactMap { song -> (Song, [(word: String, line: String?)])? in
            let matches = subjectMatches(of: song, subjects)
            return matches.isEmpty ? nil : (song, matches)
        }
        .sorted { $0.1.count > $1.1.count }
        guard !found.isEmpty else { return "No song mentions any of: \(subjects.joined(separator: ", ")) (titles, lyrics and lyrics summaries searched)." }
        var lines = ["Songs mentioning \(subjects.joined(separator: ", ")): \(found.count). Judge each from its line and summary: keep only those truly about the subject (not a homonym or a passing word)."]
        for (song, matches) in found.prefix(limit) {
            var line = "- “\(song.title)” — \(song.artist): mentions \(matches.map(\.word).joined(separator: ", "))"
            if let quote = matches.lazy.compactMap(\.line).first { line += "; line: “\(quote.prefix(110))”" }
            if let about = LyricsSummaries.shared.summary(for: song.id) { line += "; about: \(LyricsSummaries.plain(about).prefix(140))" }
            lines.append(line)
        }
        if found.count > limit { lines.append("- … \(found.count - limit) more, mentioning fewer of the words.") }
        return lines.joined(separator: "\n")
    }

    /// A song's whole lyrics, for the model to read: the lines without
    /// their times, at most `limit` characters per song, two songs at most.
    func songLyrics(_ query: SongQuery, limit: Int = 3500) -> String {
        let resolution = resolve(query)
        guard !resolution.songs.isEmpty else {
            return "No song found" + (resolution.missing.isEmpty ? "." : ": \(resolution.missing.joined(separator: ", ")).")
        }
        return resolution.songs.prefix(2).map { song in
            guard let lyrics = MusicPlayerService.lyrics(for: song) else {
                return "\(describe(song)): no lyrics in the library for this song."
            }
            var text = lyrics.hasTimedLyrics
                ? lyrics.lines.map(\.text).joined(separator: "\n")
                : lyrics.plainText
            // Blank lines between sections, never several in a row.
            text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return "\(describe(song)): no lyrics in the library for this song." }
            if text.count > limit { text = String(text.prefix(limit)) + "\n[…]" }
            return "Lyrics of \(describe(song)):\n\(text)"
        }.joined(separator: "\n\n")
    }

    private func stats(for lookup: AssistantLookup) -> String {
        let period = lookup.period ?? .month
        var keys: Set<String>?
        if let artists = lookup.songs?.artists?.nonEmpty {
            keys = Set(artists.flatMap(artistKeySet(for:)))
        }
        func keep(_ artist: String) -> Bool {
            guard let keys else { return true }
            let key = AssistantText.normalize(artist)
            return keys.contains(key) || keys.contains { AssistantText.containsWords(key, $0) }
        }

        guard let range = period.historyRange else {
            let played = songs.filter { $0.playCount > 0 && keep($0.artist) }
            let total = played.reduce(0) { $0 + $1.playCount }
            let topSongs = played.sorted { $0.playCount > $1.playCount }.prefix(15).map { "- \(label($0)): \($0.playCount)" }
            let albums = Dictionary(grouping: played, by: albumLabel)
                .map { ($0.key, $0.value.reduce(0) { $0 + $1.playCount }) }
                .sorted { $0.1 > $1.1 }
                .prefix(10)
                .map { "- \($0.0): \($0.1)" }
            return (["All-time play counts: \(total) plays of \(played.count) songs.", "Top songs:"] + topSongs + ["Top albums:"] + albums).joined(separator: "\n")
        }

        let entries = ListeningStatsService.shared.entries(in: range).filter { keep($0.artist) }
        guard !entries.isEmpty else { return "No plays in that period." }
        let time = entries.reduce(0) { $0 + $1.durationPlayed }
        func top(_ key: (ListeningStatsEntry) -> String, _ count: Int) -> [String] {
            Dictionary(grouping: entries, by: key).map { ($0.key, $0.value.count) }.sorted { $0.1 > $1.1 }.prefix(count).map { "- \($0.0): \($0.1)" }
        }
        let name = switch period {
        case .week: "the last 7 days"
        case .month: "the last 30 days"
        case .year: "the last 12 months"
        case .allTime: "all time"
        }
        var lines = ["Plays in \(name): \(entries.count), \(duration(time))."]
        // That period's habits, not the year's: a weekly recap mixed them up.
        if entries.count >= 10 {
            let calendar = Calendar(identifier: .gregorian)
            let hours = Dictionary(grouping: entries) { calendar.component(.hour, from: $0.timestamp) }
            let days = Dictionary(grouping: entries) { calendar.component(.weekday, from: $0.timestamp) }
            var habits = "Habits in \(name):"
            if let hour = hours.max(by: { $0.value.count < $1.value.count })?.key { habits += " peak hour \(hour)h" }
            if let day = days.max(by: { $0.value.count < $1.value.count })?.key, calendar.weekdaySymbols.indices.contains(day - 1) {
                habits += ", busiest day \(calendar.weekdaySymbols[day - 1])"
            }
            let night = (0..<5).reduce(0) { $0 + (hours[$1]?.count ?? 0) }
            habits += ", \(Int((Double(night) / Double(entries.count) * 100).rounded()))% of plays between midnight and 5am."
            lines.append(habits)
        }
        return (lines + ["Top songs:"] + top({ label($0.title, $0.artist, id: $0.songID) }, 15)
          + ["Top artists:"] + top(ListeningStatsService.shared.artist(for:), 10)
          + ["Top albums:"] + top({ entry in songsByID[entry.songID].map(albumLabel) ?? "\(entry.album) — \(entry.artist)" }, 10)).joined(separator: "\n")
    }

    /// Songs whose lyrics have all of `text`'s words in one line.
    private func searchLyrics(_ text: String) async -> String {
        let words = AssistantText.normalize(text).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return "No words to search." }
        let files: [(UUID, URL)] = songs.compactMap { song in libraryService.resolvedLyricsURL(for: song).map { (song.id, $0) } }
        let hits = await Task.detached(priority: .userInitiated) { () -> [(UUID, String)] in
            var hits: [(UUID, String)] = []
            for (id, url) in files {
                guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
                for rawLine in content.split(whereSeparator: \.isNewline) {
                    let line = rawLine.replacingOccurrences(of: #"\[[^\]]*\]|<[^>]*>"#, with: "", options: .regularExpression)
                    let key = " \(AssistantText.normalize(line)) "
                    if words.allSatisfy({ key.contains(" \($0)") }) {
                        hits.append((id, line.trimmingCharacters(in: .whitespaces)))
                        break
                    }
                }
                if hits.count >= 12 { break }
            }
            return hits
        }.value
        guard !hits.isEmpty else { return "No synced lyrics contain “\(text)” (only songs with lyrics files are searched)." }
        let byID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        return (["Lyrics matches:"] + hits.compactMap { id, line in byID[id].map { "- \(describe($0)): “\(line)”" } }).joined(separator: "\n")
    }

    // MARK: Formatting

    func describe(_ song: Song) -> String {
        var details = [song.album]
        if song.year > 0 { details.append(String(song.year)) }
        let genre = song.genre.trimmingCharacters(in: .whitespaces)
        if !genre.isEmpty { details.append(genre) }
        if let profile = sound[song.id] {
            details.append(profile.bpm > 0 ? "\(Int(profile.bpm.rounded())) BPM, \(profile.mood.rawValue)" : profile.mood.rawValue)
        }
        var text = "“\(song.title)” — \(song.artist) (\(details.joined(separator: ", ")))"
        if let about = LyricsSummaries.shared.summary(for: song.id) { text += " — about: \(LyricsSummaries.plain(about))" }
        return text
    }

    /// What each song's lyrics are about, for songs asked by subject.
    func themes(limit: Int = 16000) -> String {
        let summaries = LyricsSummaries.shared
        let lines = songs.compactMap { song in
            summaries.summary(for: song.id).map { "- “\(song.title)” — \(song.artist): \(LyricsSummaries.plain($0))" }
        }
        guard !lines.isEmpty else { return "No lyrics summaries yet: the user can create them in the assistant's menu (Improve the Assistant)." }
        var text = "What the lyrics are about (\(lines.count) songs):"
        for line in lines {
            if text.count + line.count > limit { text += "\n- …"; break }
            text += "\n" + line
        }
        return text
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds.isFinite ? seconds : 0))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60)h\(String(format: "%02d", minutes % 60))" : "\(minutes) min"
    }
}

extension StatsPeriod {
    var historyRange: ListeningStatsTimeRange? {
        switch self {
        case .allTime: nil
        case .week: .week
        case .month: .month
        case .year: .year
        }
    }
}

extension SongQuery {
    private static let dayFormat: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        return format
    }()

    static func day(_ date: Date) -> String { dayFormat.string(from: date) }

    /// The dates the songs were played in, both days included.
    var playedInterval: DateInterval? {
        let from = playedFrom.flatMap(Self.dayFormat.date), to = playedTo.flatMap(Self.dayFormat.date)
        guard from != nil || to != nil else { return nil }
        let end = to.flatMap { Calendar.current.date(byAdding: .day, value: 1, to: $0) } ?? .distantFuture
        let start = from ?? .distantPast
        return start < end ? DateInterval(start: start, end: end) : nil
    }

    var playedText: String { playedText(french: false) }

    func playedText(french: Bool) -> String {
        let style = Date.FormatStyle(locale: Locale(identifier: french ? "fr_FR" : "en_US")).day().month(.abbreviated).year()
        let from = playedFrom.flatMap(Self.dayFormat.date)?.formatted(style), to = playedTo.flatMap(Self.dayFormat.date)?.formatted(style)
        return [from, to].compactMap(\.self).joined(separator: french ? " au " : " to ")
    }

    /// A short line for receipts: "Daft Punk, Justice · 2000–2009".
    var summary: String {
        let french = AssistantService.prefersFrench
        var parts: [String] = []
        if nowPlaying == true { parts.append(french ? "Son en cours" : "Current song") }
        if likeNowPlaying == true { parts.append(french ? "Dans le style du son en cours" : "Like the current song") }
        for list in [titles, artists, albums, genres, playlists] {
            if let list = list?.nonEmpty { parts.append(list.prefix(3).joined(separator: ", ") + (list.count > 3 ? "…" : "")) }
        }
        if let about, AssistantLibrary.asksWholeSongs(about), let language = AssistantLibrary.language(in: about) {
            let name = Locale(identifier: french ? "fr" : "en").localizedString(forLanguageCode: language.rawValue) ?? language.rawValue
            parts.append(french ? "En \(name)" : "In \(name)")
        } else if let about = about?.first { parts.append(about.prefix(1).uppercased() + about.dropFirst()) }
        if let words = titleWords?.nonEmpty { parts.append("“" + words.joined(separator: ", ") + "”") }
        if let songMinutesFrom { parts.append("> \(songMinutesFrom) min") }
        if let songMinutesTo { parts.append("< \(songMinutesTo) min") }
        if let excluded = excludeArtists?.nonEmpty { parts.append((french ? "sans " : "without ") + excluded.joined(separator: ", ")) }
        switch mood {
        case .calm: parts.append(french ? "Calme" : "Calm")
        case .energetic: parts.append(french ? "Énergique" : "Energetic")
        default: break
        }
        switch (yearFrom, yearTo) {
        case let (from?, to?) where from == to: parts.append(String(from))
        case let (from?, to?): parts.append("\(from)–\(to)")
        case let (from?, nil): parts.append((french ? "depuis " : "since ") + String(from))
        case let (nil, to?): parts.append((french ? "jusqu’en " : "until ") + String(to))
        default: break
        }
        if playedInterval != nil { parts.append(playedText(french: french)) }
        switch sort {
        case .mostPlayed: 
            let span: String? = switch period {
            case .week: french ? "7 jours" : "7 days"
            case .month: french ? "30 jours" : "30 days"
            case .year: french ? "12 mois" : "12 months"
            default: nil
            }
            parts.append((french ? "Les plus écoutés" : "Most played") + (span.map { " · \($0)" } ?? ""))
        case .leastPlayed: parts.append(french ? "Les moins écoutés" : "Least played")
        case .recentlyPlayed: parts.append(french ? "Écoutés récemment" : "Recently played")
        case .recentlyAdded: parts.append(french ? "Derniers ajouts" : "Recently added")
        case .neverPlayed: parts.append(french ? "Jamais écoutés" : "Never played")
        case .forgotten: parts.append(french ? "Favoris oubliés" : "Forgotten favorites")
        case .newest: parts.append(french ? "Les plus récents" : "Newest")
        case .oldest: parts.append(french ? "Les plus anciens" : "Oldest")
        case .longest: parts.append(french ? "Les plus longs" : "Longest")
        case .shortest: parts.append(french ? "Les plus courts" : "Shortest")
        case .random: parts.append(french ? "Au hasard" : "Random")
        default: break
        }
        if let minutes { parts.append(minutes % 60 == 0 ? "\(minutes / 60) h" : minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60)") }
        return parts.joined(separator: " · ")
    }
}

extension Array {
    var nonEmpty: Self? { isEmpty ? nil : self }
}

/// The songs a library question is about, as the parser read them.
struct LibraryFilter: Sendable {
    var songs = SongQuery()
    var neverPlayed = false

    init(artists: [String]) {
        songs.artists = artists
    }

    init(_ parse: AssistantParse) {
        let described = parse.query
        songs.titles = described?.titles
        songs.artists = described?.artists
        songs.excludeArtists = described?.excludeArtists
        songs.albums = described?.albums
        songs.genres = described?.genres
        songs.yearFrom = described?.yearFrom
        songs.yearTo = described?.yearTo
        songs.playedFrom = described?.playedFrom
        songs.playedTo = described?.playedTo
        songs.nowPlaying = described?.nowPlaying
        songs.titleWords = described?.titleWords
        songs.songMinutesFrom = described?.songMinutesFrom
        songs.songMinutesTo = described?.songMinutesTo
        if let playlist = parse.playlist { songs.playlists = [playlist] }
        neverPlayed = described?.sort == .neverPlayed
    }

    /// Whether the question names no songs of its own.
    var namesNothing: Bool {
        [songs.titles, songs.artists, songs.excludeArtists, songs.albums, songs.genres, songs.playlists].allSatisfy { $0?.isEmpty ?? true }
            && songs.yearFrom == nil && songs.yearTo == nil && songs.playedInterval == nil && songs.nowPlaying != true && !neverPlayed
    }

    /// This filter with what a follow-up names in place of the same thing:
    /// "and by Y?" swaps the artist and keeps the years.
    func overridden(by other: LibraryFilter) -> LibraryFilter {
        var merged = self
        let named = other.songs
        if named.artists?.isEmpty == false {
            // Another artist's songs: this one's albums and titles go.
            merged.songs.artists = named.artists
            merged.songs.excludeArtists = named.excludeArtists
            merged.songs.albums = nil
            merged.songs.titles = nil
            merged.songs.nowPlaying = nil
        }
        if named.titles?.isEmpty == false || named.nowPlaying == true {
            merged.songs.titles = named.titles
            merged.songs.nowPlaying = named.nowPlaying
        }
        if named.albums?.isEmpty == false { merged.songs.albums = named.albums }
        if named.genres?.isEmpty == false { merged.songs.genres = named.genres }
        if named.yearFrom != nil || named.yearTo != nil {
            merged.songs.yearFrom = named.yearFrom
            merged.songs.yearTo = named.yearTo
        }
        if named.playedInterval != nil {
            merged.songs.playedFrom = named.playedFrom
            merged.songs.playedTo = named.playedTo
        }
        if named.playlists?.isEmpty == false { merged.songs.playlists = named.playlists }
        if other.neverPlayed { merged.neverPlayed = true }
        return merged
    }
}

/// A library question the app counted, for the one that follows it.
struct LibraryAsk: Sendable {
    /// The question, as the model reads the next one against.
    var message: String
    var filter: LibraryFilter
    var period: StatsPeriod?
    var question: LibraryQuestion
    /// The songs the answer was about.
    var songs: SongQuery?
    /// Places skipped, then shown: "and the rest?" goes on from there.
    var skip = 0
    var shown = 0
}
