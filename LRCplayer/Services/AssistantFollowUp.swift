import Foundation

/// The songs a turn of the conversation was about and what was done with
/// them, for the next one to change, replay, or turn into something else.
struct AssistantRequest: Sendable {
    /// What was done with the songs; nil when they were only listed or asked about.
    var type: AssistantActionType?
    var queries: [SongQuery]
    /// What the dates named are called ("Été 2023").
    var title: String?
    var dates: ListeningDates?
    /// The playlist it made or changed.
    var playlistID: UUID?
    /// The name the app gave it: a changed playlist is only renamed when the
    /// user hasn't named it.
    var autoName: String?
    var subjects: [String] = []
    /// How long they listened, for "how many days is that".
    var hours: Double?
    /// Songs waiting for the user to say which playlist.
    var asksPlaylist = false
}

/// What to do with a message, when its words and the turn before say it.
indirect enum AssistantStep: Sendable {
    struct Act: Sendable {
        var type: AssistantActionType
        var queries: [SongQuery] = []
        var name: String?
        var autoName: String?
        var title: String?
        var dates: ListeningDates?
        var subjects: [String] = []
        /// The playlist of the turn before is changed, not another one made.
        var corrects = false
        var playlistID: UUID?
        var playlist: String?
        /// For a sleep timer; its songs, if any, start too.
        var minutes: Int?
        /// Only a look at them: what came before is still what's changed next.
        var isLook = false
    }

    case act(Act)
    /// Songs described with nothing to do: shown.
    case list(Act)
    /// "What did I listen to on…"
    case listened(ListeningDates, SongQuery)
    case compare([String])
    case say(french: String, english: String)
    case askPlaylist([SongQuery])
    /// Only if the message does go on from the one before: words in it
    /// weren't understood.
    case ifContinuing(AssistantStep)
}

/// Reads a message against the turn before it. The on-device model reads
/// each message nearly alone and makes things up when it's missing the
/// context; what can be worked out from the words is worked out here.
enum AssistantFollowUp {
    /// Words that say nothing about the songs.
    static let known: Set<String> = [
        "jamais", "never", "ever", "preferes", "preferees", "prefere", "favoris", "favorites", "favorite", "derniere", "dernier", "dernieres", "derniers", "last", "avaient", "ont", "sont", "suis", "are", "am", "have", "ive", "que", "qui", "mieux", "best", "laisse", "tomber", "possible", "paroles", "lyrics", "instrumental", "biblio", "bibliotheque", "library", "neuf", "forget", "pense", "think", "peut", "etre", "maybe", "bref", "anyway",
        "et", "and", "pour", "for", "chez", "pareil", "idem", "meme", "memes", "chose", "same", "thing", "what", "about", "how", "aussi", "also", "too",
        "alors", "then", "puis", "maintenant", "now", "ok", "okay", "okey", "quoi", "ca", "donne", "est", "c", "si", "if", "y", "t", "ya", "du", "coup", "tiens", "bah", "ben", "bon", "hein", "allez", "vas", "well", "so",
        "cree", "creer", "crees", "creee", "genere", "generer", "fais", "faire", "fait", "refais", "make", "create", "build", "do", "nouvelle", "nouveau", "new", "compose", "prepare",
        "transforme", "turn", "into", "autolist", "voulais", "voulait", "dire", "meant", "mean", "i", "plutot", "instead", "rather", "non", "no", "pas", "not", "enfait", "faite",
        "ces", "cela", "them", "these", "those", "ceux", "celles", "celle", "celui", "eux", "dentre", "entre", "deux", "both", "all", "tous", "toutes", "tout", "autre", "autres", "another", "one", "ones",
        "vide", "empty", "peux", "tu", "can", "you", "could", "pourrais", "want", "voudrais", "is", "as", "mettre", "mettez", "lancer", "envoie", "finalement", "actually", "enfin", "mais", "but",
        "rajoute", "rajouter", "ajoute", "ajouter", "add", "enleve", "enlever", "retire", "retirer", "vire", "virer", "remove", "without", "sans", "sauf", "except", "encore", "again", "more",
        "que", "seulement", "juste", "uniquement", "only", "just", "plus", "moins", "less", "tres", "very", "trop", "vraiment", "really", "assez", "beaucoup", "sera", "etait", "cest", "its", "it", "was",
        "melange", "melanger", "shuffle", "mix", "surprise", "courte", "court", "courtes", "longue", "long", "longues", "shorter", "longer", "minutes", "minute", "min", "heure", "heures", "hour", "hours", "h",
        "pardon", "sorry", "oups", "oops", "jecoute", "jai", "je", "ecoute", "ecoutes", "ecoutais", "ecoutee", "ecoutees", "played", "listened", "listen", "did", "joues", "jouees", "plait", "sil", "te", "veux", "s",
    ]
    /// Words that take the last request back: what it made is changed.
    private static let correcting: Set<String> = [
        "voulais", "voulait", "meant", "mean", "plutot", "instead", "rather", "non", "no", "finalement", "actually", "pardon", "sorry", "oups", "oops", "enfait"
    ]
    private static let asking: Set<String> = [
        "combien", "pourquoi", "quel", "quelle", "quels", "quelles", "laquelle", "lequel", "who", "why", "which", "when", "quand", "comment", "est ce"
    ]

    /// "Maintenant", "et pour l'": all that may surround dates for them not to
    /// be the name of a playlist ("supprime Été 2023" is about the playlist).
    static let lightWords: Set<String> = [
        "maintenant", "et", "pour", "l", "le", "la", "de", "du", "en", "pareil", "idem", "meme", "chose", "mais", "plutot", "aussi", "ok", "stp", "svp",
        "je", "voulais", "dire", "alors", "non", "finalement", "enfin", "pendant", "c", "cest", "etait", "i", "meant", "mean", "no", "then", "actually", "sorry", "pardon",
        "fait", "tiens", "bah", "coup", "rajoute", "ajoute", "add", "sil", "te", "plait",
        "now", "and", "for", "the", "same", "but", "what", "about", "also", "too", "please", "instead", "rather"
    ]

    static func step(_ parse: AssistantParse, message: String, after previous: AssistantRequest?) -> AssistantStep? {
        var parse = parse
        let text = AssistantText.normalize(message).replacingOccurrences(of: "en fait", with: "enfait")
        let words = text.split(separator: " ").map(String.init)
        let set = Set(words)
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        // "Combien y'en a": of those songs.
        if let previous, !previous.queries.isEmpty, !previous.queries.allSatisfy(\.isUnfiltered), has(#"^(et |and |ca fait |du coup )*(combien|how many)( (il )?y ?(en )?a| ca fait| en tout| de (sons?|titres?|morceaux)| are there| (is|are) (that|they)| in total| songs?)*$"#) {
            var look = act(nil, previous.queries, title: previous.title, dates: previous.dates, subjects: previous.subjects)
            look.isLook = true
            return .list(look)
        }
        // "Le premier c'est quoi".
        if var top = previous?.queries.first, top.titles == nil, has(#"^(et |c est quoi |cest quoi |what s |whats |what is )?(le premier|la premiere|the first)( one)?( c est quoi| cest quoi| c est qui)?$"#) {
            top.limit = 1
            var look = act(nil, [top], title: previous?.title, dates: previous?.dates, subjects: previous?.subjects ?? [])
            look.isLook = true
            return .list(look)
        }
        let isAsking = !set.isDisjoint(with: asking) || has(#"\b(cest quoi|what is|whats|what s|est ce que|jai ecoute quoi|quest ce)\b"#)
            || has(#"^((et|c est|cest|mais|a|avec|de|par|pour|ok|bon) )*qui\b"#)
        let own = parse.partial
        let acts = parse.intent != nil || parse.asksToPlay

        if has(#"\b(supprime|supprimer|efface|effacer|vire|delete|remove|erase)\b.*\b(toutes|all|every)\b.*\bplaylists?\b"#) {
            return .say(french: "Toutes d’un coup, je préfère pas\u{00A0}: dis-moi laquelle supprimer.", english: "Not all at once: tell me which one to delete.")
        }
        // "Je dors dans 30 min mets un truc doux", then "en fait 45 min".
        if parse.intent == .sleepTimer, let minutes = parse.minutes {
            return .act(.init(type: .sleepTimer, queries: parse.asksToPlay ? parse.query.map { [$0] } ?? [] : [], minutes: minutes))
        }
        if previous?.type == .sleepTimer, let minutes = own.minutes, parse.intent == nil, !parse.asksToPlay {
            return .act(.init(type: .sleepTimer, minutes: minutes))
        }

        // "Joue le premier".
        if var top = previous?.queries.first, has(#"^(joue|mets|lance|play|put on)( moi)?( le| la| the)? ?(premier|premiere|first)( one)?$"#) {
            if top.albums == nil || top.sort != nil { top.limit = 1 }
            if let artist = top.artists?.first, top.artists?.count != 1 { top.artists = [artist]; top.limit = nil }
            top.minutes = nil
            return .act(act(.playNow, [top], title: previous?.title, dates: previous?.dates, subjects: previous?.subjects ?? []))
        }

        // Which playlist, asked just before.
        if let previous, previous.asksPlaylist, !isAsking {
            var act = AssistantStep.Act(type: .addToPlaylist, queries: previous.queries)
            if let playlist = parse.playlist {
                act.playlist = playlist
                return .act(act)
            }
            if has(#"\b(derniere|dernier|last|latest|newest|recente)\b"#) {
                act.playlist = ""
                return .act(act)
            }
        }

        if text.range(of: #"^(plus|moins|un peu plus|un peu moins|too|a bit)? ?(fort|bas|loud|louder|quieter|turn it (up|down)|monte le son|baisse le son|monte le volume|baisse le volume|volume up|volume down)$"#, options: .regularExpression) != nil {
            return .say(french: "Le volume, c’est avec les boutons de ton appareil\u{00A0}: je n’y ai pas accès.", english: "Volume is on your device’s buttons: I can’t change it.")
        }
        // "Fais-en une playlist et appelle-la X".
        if parse.intent == .createPlaylist, parse.newName == nil,
           let found = message.range(of: #"(?i)\b(appelle|nomme|call|name)[\s-]+(la|le|it)\s+"#, options: .regularExpression) {
            let name = message[found.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\"'«»“”.!?,").union(.whitespacesAndNewlines))
            if !name.isEmpty { parse.newName = name }
        }

        // The playlist just made: "supprime-la", "appelle-la X".
        if let previous, let id = previous.playlistID, parse.playlist == nil {
            let lead = #"^((ok|non|no|bon|et|and|allez|vas y|finalement|enfait|maintenant|now) )*"#
            if has(lead + #"(supprime|efface|vire|jette|delete|remove|trash)( (la|le|ca|it|that|this|cette|playlist|one))*( (sil|te|plait|please|maintenant|now))*$"#) {
                return .act(.init(type: .deletePlaylist, playlistID: id))
            }
            if let found = message.range(of: #"(?i)\b(renomme|renommes|appelle|appelles|nomme|rename|call|name)[\s-]+((la|le|it|that|this)(\s+(playlist|en|to))*|en|to)\s+\S.*$"#, options: .regularExpression),
               !isAsking, parse.intent != .createPlaylist {
                let name = String(message[found])
                    .replacingOccurrences(of: #"(?i)^\S+?[\s-]+((la|le|it|that|this)(\s+(playlist|en|to))*|en|to)\s+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'«»“”.!?,").union(.whitespacesAndNewlines))
                if !name.isEmpty {
                    return .act(.init(type: .renamePlaylist, queries: previous.queries, name: name, title: previous.title, dates: previous.dates, subjects: previous.subjects, playlistID: id))
                }
            }
        }

        // "Combien de jours" after hours.
        if let hours = previous?.hours, has(#"\b(combien de jours|how many days|en jours|in days)\b"#) {
            let days = (hours / 24).formatted(.number.precision(.fractionLength(1)).locale(Locale(identifier: "fr_FR")))
            let english = (hours / 24).formatted(.number.precision(.fractionLength(1)).locale(Locale(identifier: "en_US")))
            return .say(french: "Ça fait **\(days) jours** de musique non-stop.", english: "That’s **\(english) days** of nonstop music.")
        }

        // Dates: said, or told from the ones before ("la veille", "l'été d'avant").
        let shifted = previous?.dates.flatMap { $0.shifted(by: text) }
        let loneYear = own.yearFrom != nil && own.yearFrom == own.yearTo ? own.yearFrom : nil
        let season = parse.listening == nil ? previous?.dates.flatMap { ListeningDates.season(in: text, sameYearAs: $0) } : nil
        let moved = shifted ?? season ?? (parse.listening == nil ? loneYear.flatMap { previous?.dates?.moved(to: $0) } : nil)
        let dates = shifted ?? parse.listening ?? moved ?? (previous?.dates != nil || has(#"ecout|listen|played|heures|hours|musique|music"#) ? ListeningDates(calendarYearIn: text) : nil)

        if !acts, let dates, !has(#"\b(artistes?|artists?|albums?|genres?|groupes?|bands?)\b"#) {
            let wasQuestion = previous != nil && previous?.type == nil && previous?.dates != nil
            let asksListening = has(#"\b(jai|j ai|j ecoutais|jecoutais|did i|have i|do i|on a|javais|i listen|ive|i was|was i|obsede|obsedee|accro|obsessed)\b"#) || (isAsking && has(#"ecout|listen|played|heures|hours"#))
            if asksListening || (wasQuestion && Set(parse.leftover).isSubset(of: known.union(["avant", "before", "veille", "davant", "day", "year", "summer", "annee", "lannee"]))) {
                return .listened(dates, own)
            }
        }

        if parse.artists.count >= 2, !acts, has(#"\b(meilleure?|mieux|prefere|better|best|vs|versus|entre|between|ou|or|plus|more|gagne|wins?)\b"#) {
            return .compare(parse.artists)
        }

        // "Ajoute ce son à ma playlist préférée": which one?
        if parse.playlist == nil, has(#"\b(ajoute|ajouter|rajoute|mets|met|add|put)\b.*\b(a|dans|to|in|into|on) (ma|une|la|my|a|the) playlist\b"#), !has(#"\bnouvelle|new\b"#) {
            return .askPlaylist([parse.query ?? SongQuery(nowPlaying: true)])
        }

        // "Laquelle ?": the choices again.
        if let previous, previous.asksPlaylist, has(#"\b(laquelle|lesquelles|which)\b"#) { return .askPlaylist(previous.queries) }

        guard !isAsking || (previous?.type != nil && set.contains("quoi")) else { return nil }
        if let previous, let step = change(previous, parse: parse, own: own, text: text, words: words, dates: dates, moved: moved, has: has) { return step }

        // Songs described and nothing to do with them: they're shown.
        if let query = parse.query, !acts, parse.playlist == nil,
           query.sort != nil || query.about != nil || query.titleWords != nil || query.yearFrom != nil || query.yearTo != nil || query.playedFrom != nil || query.mood != nil || query.genres != nil,
           has(#"\b(sons?|songs?|chansons?|morceaux|titres?|musiques?|tracks?|top|hits|quoi de neuf|what ?s new)\b"#), !has(#"\b(artistes?|artists?|albums?|genres?|groupes?)\b"#),
           Set(parse.leftover.filter { Int($0) == nil }).isSubset(of: known) {
            return .list(act(nil, [query], title: parse.listening?.title, dates: parse.listening, subjects: parse.subjects))
        }
        return nil
    }

    // MARK: Changes

    private static func change(
        _ previous: AssistantRequest, parse: AssistantParse, own: SongQuery, text: String, words: [String],
        dates: ListeningDates?, moved: ListeningDates?, has: (String) -> Bool
    ) -> AssistantStep? {
        guard !previous.queries.isEmpty, parse.playlist == nil || parse.query?.playlists == nil && parse.intent == .createPlaylist else { return nil }
        let set = Set(words)
        var own = own
        // "And the shortest?" after a question about one song: another
        // question, not that song changed.
        if previous.type == nil, previous.queries.count == 1, previous.queries[0].titles != nil, parse.intent == nil, !parse.asksToPlay { return nil }
        // "Pareil" is like the turn before, not like the song playing.
        if set.contains("pareil") { own.likeNowPlaying = nil }
        // A misheard title ("mets-les en playlist" isn't "En feu").
        if parse.intent == .createPlaylist || set.contains("playlist"), pointsBack(words, playing: parse.asksToPlay) { own.titles = nil }
        if parse.asksToPlay, words.count <= 4, pointsBack(words, playing: true) { own.titles = nil }
        let adds = has(#"^((et|ok|and) )?(rajoute|rajouter|ajoute|ajouter|add)\b"#)
        if adds, own.titles != nil {
            guard previous.type == .createPlaylist, parse.intent == nil else { return nil }
            var next = act(.createPlaylist, previous.queries + [SongQuery(titles: own.titles, artists: own.artists)], title: previous.title, dates: previous.dates, subjects: previous.subjects)
            next.autoName = previous.autoName
            next.corrects = true
            next.playlistID = previous.playlistID
            return .act(next)
        }
        // Named with a word that means something else ("called Spring Me").
        let isNamed = parse.newName != nil && parse.intent == .createPlaylist && pointsBack(words, playing: false)
        if isNamed { own = SongQuery() }
        let dates = isNamed ? nil : dates
        guard own.nowPlaying != true, own.likeNowPlaying != true, own.titles == nil else { return nil }
        if let dates {
            own.playedFrom = SongQuery.day(dates.from)
            own.playedTo = SongQuery.day(dates.to)
            if moved != nil { own.yearFrom = nil; own.yearTo = nil }
        }
        let only = has(#"\b(que|seulement|uniquement|only|just|juste)\b"#)
        let dateWords: Set<String> = dates == nil ? [] : ["ete", "hiver", "automne", "printemps", "lete", "lhiver", "lautomne", "summer", "winter", "fall", "autumn", "spring", "avant", "before", "after", "dapres", "davant", "annee", "year", "mois", "month", "semaine", "week", "jour", "day", "veille", "lendemain"]
        let named = Set(isNamed ? AssistantText.normalize(parse.newName ?? "").split(separator: " ").map(String.init) + ["called", "call", "nomme", "appelee", "nommee", "named", "appelle"] : [])
        let unknown = parse.leftover.filter { !named.contains($0) && Int($0) == nil && !known.contains($0) && !dateWords.contains($0) }
        var subjects = parse.subjects
        // "Que les chats": of those songs, the ones about cats.
        if only, own.about == nil, own.artists == nil, (1...2).contains(unknown.count), previous.queries.contains(where: { $0.about != nil }) {
            own.about = [unknown.joined(separator: " ")]
            subjects = own.about ?? []
        }
        // "Now hate" after "with love in the title", "et la guerre" after a subject.
        if own.titleWords == nil, own.about == nil, own.artists == nil, unknown.count == 1, words.count <= 5, has(#"^(et|and|now|maintenant|puis|then|plutot|non|no|pareil|same)\b"#) {
            if previous.queries[0].titleWords != nil { own.titleWords = unknown }
            else if previous.queries[0].about != nil { own.about = unknown; subjects = unknown }
        }
        let understood = unknown.isEmpty || own.about == [unknown.joined(separator: " ")] || own.titleWords == unknown
        let names = own.artists != nil || own.genres != nil || own.albums != nil || own.about != nil || own.titleWords != nil
            || own.yearFrom != nil || own.yearTo != nil || own.playedFrom != nil
        if own.minutes == nil {
            let length = previous.queries.first?.minutes, count = previous.queries.first?.limit ?? 25
            if has(#"\b(plus courte?s?|shorter|moins long(?:ue)?s?|trop long(?:ue)?s?|too long)\b"#) {
                if let length { own.minutes = max(5, length / 2) } else { own.limit = max(3, count / 2) }
            } else if has(#"\b(plus long(?:ue)?s?|longer|moins courte?s?|trop courte?s?|too short)\b"#) {
                if let length { own.minutes = length * 2 } else { own.limit = count * 2 }
            }
            if own.minutes != nil || own.limit != nil, own.sort == .longest || own.sort == .shortest { own.sort = nil }
        }
        let modifies = own.sort != nil || own.mood != nil || own.limit != nil || own.minutes != nil || own.excludeArtists != nil || own.songMinutesFrom != nil || own.songMinutesTo != nil || own.withLyrics != nil || own.bpmFrom != nil || own.bpmTo != nil
        // "En playlist", on its own, too.
        let points = pointsBack(words, playing: parse.asksToPlay) || has(#"^((ok|et|and|now|maintenant) )?(en|as|as a|into|into a|in a) playlist( stp| please)?$"#)
        let toPlaylist = parse.intent == .createPlaylist || has(#"\b(en|into|in|as|une|a) playlist\b"#)
        let again = has(#"\b(encore|again|refais|recommence|(une?|another|une) ?autre|another)\b"#)
        let corrects = !correcting.isDisjoint(with: set)
        func result(_ step: AssistantStep) -> AssistantStep { understood ? step : .ifContinuing(step) }

        // Another action for the same songs, changed on the way ("fais une
        // playlist avec 20 d'entre eux").
        if toPlaylist || parse.asksToPlay || parse.intent == .playNext || parse.intent == .playLater {
            guard points, !names || corrects else { return nil }
            let type: AssistantActionType = toPlaylist ? .createPlaylist : parse.intent == .playNext ? .playNext : parse.intent == .playLater ? .playLater : .playNow
            var next = act(type, previous.queries.map { merge(own, over: $0) }, title: dates?.title ?? previous.title, dates: dates ?? previous.dates, subjects: subjects.isEmpty ? previous.subjects : subjects)
            next.name = parse.newName
            return result(.act(next))
        }
        guard parse.intent == nil else { return nil }

        func step(_ queries: [SongQuery], corrects: Bool) -> AssistantStep {
            var next = act(previous.type, queries, title: names && dates == nil && own.yearFrom != nil ? nil : dates?.title ?? previous.title, dates: dates ?? previous.dates, subjects: subjects.isEmpty ? previous.subjects : subjects)
            next.corrects = corrects
            next.playlistID = corrects ? previous.playlistID : nil
            guard previous.type != nil else { return result(.list(next)) }
            return result(.act(next))
        }

        // "Rajoute l'hiver aussi", "ajoute du Stromae".
        if names, own.excludeArtists == nil, has(#"\b(rajoute|rajouter|ajoute|ajouter|add)\b"#) {
            // Said in passing, it's the same kind of songs: the order stays.
            var added = previous.queries.last.map { merge(own, over: $0) } ?? own
            if own.artists != nil, own.playedFrom == nil { added.playedFrom = previous.queries.last?.playedFrom; added.playedTo = previous.queries.last?.playedTo }
            if previous.type == .createPlaylist || previous.type == nil {
                var next = act(previous.type, previous.queries + [added], title: [previous.title, dates?.title].compactMap(\.self).joined(separator: " + "), dates: dates ?? previous.dates, subjects: subjects.isEmpty ? previous.subjects : subjects)
                if dates == nil, let artists = own.artists { next.autoName = ([previous.autoName].compactMap(\.self) + artists).joined(separator: " + ") }
                next.corrects = true
                next.playlistID = previous.playlistID
                return result(previous.type == nil ? .list(next) : .act(next))
            }
            return result(.act(act(.playLater, [added], title: dates?.title, dates: dates, subjects: subjects)))
        }
        if names {
            return step([merge(own, over: previous.queries[0])] + (own.excludeArtists != nil ? previous.queries.dropFirst().map { merge(own, over: $0) } : []), corrects: corrects || only)
        }
        if modifies {
            return step(previous.queries.map { merge(own, over: $0) }, corrects: !again)
        }
        if again, words.count <= 5 || !understood {
            return step(previous.queries, corrects: false)
        }
        if has(#"^(melange|melanger|shuffle)\b"#) {
            return step(previous.queries.map { var query = $0; query.shuffled = true; return query }, corrects: true)
        }
        return nil
    }

    private static func act(_ type: AssistantActionType?, _ queries: [SongQuery], title: String?, dates: ListeningDates?, subjects: [String]) -> AssistantStep.Act {
        AssistantStep.Act(type: type ?? .playNow, queries: queries, autoName: autoName(queries, title: title), title: title, dates: dates, subjects: subjects)
    }

    /// "Stromae · Été 2023"; the summary of the songs when no dates name them.
    static func autoName(_ queries: [SongQuery], title: String?) -> String? {
        guard let first = queries.first else { return nil }
        guard first.playedFrom != nil, let title, !title.isEmpty else {
            let summary = first.summary
            return summary.isEmpty ? nil : summary
        }
        return ((first.artists ?? []) + [title]).joined(separator: " · ")
    }

    /// "Crées-en une", "ça", "them": words for the songs just before.
    private static func pointsBack(_ words: [String], playing: Bool) -> Bool {
        let pointing: Set<String> = ["ca", "cela", "ces", "them", "these", "those", "that", "it", "voulais", "meant", "plutot", "instead", "rather", "finalement", "actually", "eux", "dentre", "deux", "both", "ceux"]
        if !pointing.isDisjoint(with: words) || ["avec", "with"].contains(words.last ?? "") { return true }
        let pairs = Array(zip(words, words.dropFirst()))
        if pairs.contains(where: { $0 == "en" && ["une", "un"].contains($1) || ["mets", "met", "put", "joue", "lance"].contains($0) && ["les", "le", "la"].contains($1) && words.last == "playlist" }) { return true }
        // "Joue-les", "joue la playlist".
        let polite: Set<String> = ["sil", "te", "plait", "please", "maintenant", "now", "alors", "du", "coup"]
        let last = words.last { !polite.contains($0) } ?? ""
        return playing && (["les", "la", "le"].contains(last) || pairs.contains { ["la", "the", "cette", "this"].contains($0) && $1 == "playlist" })
    }

    /// The previous songs, with what the new words change.
    static func merge(_ new: SongQuery, over old: SongQuery) -> SongQuery {
        var query = old
        if let from = new.playedFrom {
            query.playedFrom = from
            query.playedTo = new.playedTo
            query.period = nil
        }
        if new.yearFrom != nil || new.yearTo != nil {
            query.yearFrom = new.yearFrom
            query.yearTo = new.yearTo
        }
        if let artists = new.artists {
            query.artists = artists
            query.titles = nil
            query.albums = nil
            query.excludeArtists = nil
        }
        if let excluded = new.excludeArtists {
            query.excludeArtists = Array(Set((query.excludeArtists ?? []) + excluded)).sorted()
            if let artists = query.artists?.filter({ !excluded.contains($0) }) { query.artists = artists.nonEmpty }
        }
        if let albums = new.albums { query.albums = albums; query.titles = nil }
        if let genres = new.genres { query.genres = genres; query.titles = nil }
        if let about = new.about { query.about = about; query.titles = nil }
        if let titleWords = new.titleWords { query.titleWords = titleWords; query.titles = nil }
        // Dates alone read as "most played": the order asked before stays.
        if let sort = new.sort, sort != .mostPlayed || new.playedFrom == nil || old.sort == nil { query.sort = sort }
        if let mood = new.mood {
            query.mood = mood
            query.sort = new.sort
        }
        if let period = new.period {
            query.period = period
            query.playedFrom = nil
            query.playedTo = nil
        }
        if let minutes = new.minutes { query.minutes = minutes; query.limit = nil }
        if let limit = new.limit { query.limit = limit; query.minutes = nil }
        if new.songMinutesFrom != nil || new.songMinutesTo != nil {
            query.songMinutesFrom = new.songMinutesFrom
            query.songMinutesTo = new.songMinutesTo
        }
        query.withLyrics = new.withLyrics ?? old.withLyrics
        query.versions = new.versions ?? old.versions
        return query
    }
}
