import Foundation

/// What the user's own words say, read without a model: the songs they
/// describe and, when a phrase leaves no doubt, what to do with them.
/// Apple's on-device model is good at telling what someone wants but makes
/// up details when it fills a long form; the details come from here instead.
struct AssistantParse: Sendable {
    /// The songs described, nil when the words describe none.
    var query: SongQuery?
    /// What the words say of the songs even when it isn't enough to choose
    /// some ("plus calme", "que 10"): for changing the ones before.
    var partial = SongQuery()
    /// An action a phrase spells out ("vide la file", "après ce son").
    var intent: AssistantActionType?
    /// A verb asking to hear something ("joue", "mets", "play").
    var asksToPlay = false
    /// An existing playlist named in the request.
    var playlist: String?
    /// After "rename … to" / "appelée": a name for a playlist.
    var newName: String?
    var minutes: Int?
    var autoUpdate = false
    var shuffle: Bool?
    /// What the songs talk about ("l'espace", "the moon").
    var subjects: [String] = []
    /// The library's artists named, for chat answers' facts.
    var artists: [String] = []
    /// What's left of a request to play that names nothing in the library
    /// ("joue moi Wejdene"), to say it wasn't found.
    var unknown: String?
    /// When the songs were listened to ("l'été 2023").
    var listening: ListeningDates?
    /// The words read as nothing: neither a name nor a filler word.
    var leftover: [String] = []
}

extension AssistantLibrary {
    func parse(_ request: String) -> AssistantParse {
        var parse = AssistantParse()
        var text = AssistantText.normalize(request)
        var query = SongQuery()
        var described = false

        func has(_ phrases: [String]) -> Bool {
            phrases.contains { AssistantText.containsWords(text, $0) }
        }
        func remove(_ phrase: String) {
            text = " \(text) ".replacingOccurrences(of: " \(phrase) ", with: " ").trimmingCharacters(in: .whitespaces)
        }
        /// Whether a phrase is there, taking it out so "après ce son" isn't
        /// also read as "this song".
        func take(_ phrases: [String]) -> Bool {
            let found = phrases.filter { AssistantText.containsWords(text, $0) }
            found.sorted { $0.count > $1.count }.forEach(remove)
            return !found.isEmpty
        }

        // What to do, when it's said plainly.
        let stopping = has(["arrete", "arreter", "stop", "stoppe", "coupe", "couper", "pause", "eteins", "sleep", "minuteur", "timer", "endors"])
        let bedtime = text.range(of: #"\b(dors|dodo|couche|sleeping|asleep|sleep|bed) (dans|in|d ici)\b"#, options: .regularExpression) != nil
        if stopping || bedtime, let minutes = Self.firstNumber(in: text, before: ["min", "mins", "minute", "minutes", "mn"]) {
            parse.intent = .sleepTimer
            parse.minutes = minutes
        } else if stopping, let hours = Self.firstNumber(in: text, before: ["h", "heure", "heures", "hour", "hours"]) {
            parse.intent = .sleepTimer
            parse.minutes = hours * 60
        } else if stopping, take(["a la fin de ce son", "a la fin de la chanson", "a la fin du son", "a la fin de ce titre", "at the end of this song", "at the end of the song", "after this song", "apres ce son", "apres cette chanson"]) {
            parse.intent = .sleepTimer
            parse.minutes = 0
        } else if take(["vide la file", "vider la file", "efface la file", "clear the queue", "clear queue", "empty the queue", "vide la file d attente", "supprime la file"]) {
            parse.intent = .clearQueue
        } else if take(["apres ce son", "apres cette chanson", "apres ce titre", "apres ce morceau", "apres celle ci", "apres celui ci", "juste apres", "ensuite", "play next", "after this", "after this one", "after this song", "next up", "a la fin de ce son", "quand ce son", "en suivant", "a la suite"]) {
            parse.intent = .playNext
        } else if take(["a la fin de la file", "en fin de file", "ajoute a la file", "ajoute la a la file", "dans la file", "add to the queue", "add to queue", "to the queue", "at the end of the queue", "queue up"]) {
            parse.intent = .playLater
        } else if let first = text.split(separator: " ").first, ["montre", "montre moi", "ouvre", "affiche", "show", "open", "va"].contains(String(first)) {
            parse.intent = .open
        } else if has(["playlist", "autolist"]), has(["cree", "creer", "creee", "genere", "generer", "fais", "faire", "fait", "make", "create", "build", "nouvelle", "new", "compose", "prepare"]) {
            parse.intent = .createPlaylist
        }

        if parse.intent == nil, text.range(of: #"^(une?|a|la|my|ma) (petite |autre |new )?(playlist|autolist)\b"#, options: .regularExpression) != nil, parse.query == nil,
           text.split(separator: " ").count > 2 {
            parse.intent = .createPlaylist
        }
        parse.asksToPlay = has(["joue", "jouer", "mets", "met", "mettre", "lance", "lancer", "passe", "envoie", "ecouter", "play", "put on", "je veux", "j ai envie", "fais moi ecouter"])
        // "Si j'étais un pingouin tu me ferais écouter quoi": a question.
        // "Une musique pour cuisiner": asked without a verb.
        if parse.intent == nil, text.range(of: #"^(une?|de la|du|des|some|a) (musiques?|sons?|chansons?|morceaux?|music|songs?|truc) (pour|for|to)\b"#, options: .regularExpression) != nil { parse.asksToPlay = true }
        // "Give me something calm", "trouve-moi un truc doux": to hear, unless
        // it's something to know ("donne-moi un truc marrant sur Stromae").
        if parse.intent == nil, text.range(of: #"\b(donne|file|trouve|sors|propose|balance|fais) moi (juste )?(quelque chose|(un|une|des|du|de la|de) (petite?s? |bons? |bonnes? )?(trucs?|sons?|musiques?|chansons?|morceaux?|titres?))\b|\b(give|get|find|gimme|i want|i need|i d like)( me)? (something|anything|(some|a) (good |nice )?(songs?|music|tracks?|tunes?))\b|\bil me faut (quelque chose|(un|une|des|du|de la) (trucs?|sons?|musiques?|chansons?|morceaux?))\b"#, options: .regularExpression) != nil,
           text.range(of: #"\b(truc|chose|something|anything)\b.* (sur|about)\b|\b(blagues?|joke|anecdotes?|infos?|facts?|to know|to read|to eat|a manger|a savoir|a lire)\b"#, options: .regularExpression) == nil { parse.asksToPlay = true }
        if text.hasPrefix("balance ") || text.contains(" balance ") { parse.asksToPlay = true }
        if has(["quoi", "what", "combien", "how many", "how long", "quand", "when", "pourquoi", "why"]) || text.hasPrefix("si ") || text.hasPrefix("if ") { parse.asksToPlay = false }
        parse.autoUpdate = has(["se met a jour", "mise a jour", "se mette a jour", "auto", "automatique", "dynamique", "evolue", "se renouvelle", "update", "updates", "updating", "refresh", "autolist", "smart"])

        // "Qui parlent de l'espace", "songs about the moon": what the songs
        // talk about, looked for in their titles, lyrics and lyrics summaries.
        _ = take(["of my library s", "from my library s", "in my library s", "dans ma bibliotheque", "de ma bibliotheque", "dans ma biblio", "de ma biblio", "in my library", "from my library", "of my library", "my library s"])
        // "Avec des expressions françaises", "with Spanish lines", "en
        // allemand": lines sung in a language, found by the app line by line.
        let languageTrigger = #"\b((des |de |d )?(expressions?|mots?|phrases?|paroles?|passages?|lignes?|bouts?) (en |d |de )?)?(francais|francaise|francaises|espagnol|espagnole|allemand|allemande|italien|italienne|japonais|japonaise|portugais|anglais|anglaise)\b|\b(french|spanish|german|italian|japanese|portuguese|english) (expressions?|words?|lines?|phrases?|lyrics|bits?|parts?)\b|\b(french|spanish|german|italian|japanese|portuguese|english) (songs?|music|tracks)\b|\bin (french|spanish|german|italian|japanese|portuguese|english)\b"#
        if query.about == nil, let range = text.range(of: languageTrigger, options: .regularExpression),
           AssistantLibrary.language(in: [String(text[range])]) != nil {
            let subject = String(text[range])
            query.about = [subject]
            parse.subjects = [subject]
            described = true
            text.removeSubrange(range)
            text = text.replacingOccurrences(of: #"\b(ayant|avec|with|having|qui ont|that have|contenant|containing)( des| de| d)?\s*(dedans|inside|in them)?\s*$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        // "With the word love in the title", "dont le titre contient amour".
        let titlePatterns = [
            #"\b(?:avec |with |ayant |having |contenant |containing )?(?:le mot |the word |les mots |the words )?(\S+(?: (?:et|ou|and|or) \S+)?) (?:dans|in) (?:le |leur |les |the |their )?(?:titres?|titles?|noms?|names?)\b"#,
            #"\b(?:dont|qui ont) (?:le |leur |les )?(?:titres?|noms?) (?:contient|contiennent|a|ont|avec) (?:le mot |les mots )?(\S+)"#,
            #"\bwhose (?:titles?|names?) (?:contains?|has|have|say) (?:the word )?(\S+)"#,
        ]
        for pattern in titlePatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern), let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let whole = Range(found.range, in: text), let words = Range(found.range(at: 1), in: text) else { continue }
            query.titleWords = text[words].split(separator: " ").map(String.init).filter { !["et", "ou", "and", "or"].contains($0) }
            described = true
            text.removeSubrange(whole)
            break
        }

        // "Le son qui dit alors on danse": its title, or a line of it.
        if let range = text.range(of: #"\b(son|chanson|morceau|musique|titre|celle|celui|song|one|track) (ou il dit|ou ca dit|ou elle dit|qui (dit|fait|commence par)|that (goes|says)) "#, options: .regularExpression) {
            let line = String(text[range.upperBound...])
            if songs.contains(where: { AssistantText.containsWords(AssistantText.normalize($0.title), line) }) { query.titles = [line] } else {
                query.about = [line]
                query.limit = 1
                parse.subjects = [line]
            }
            described = true
            text = String(text[..<range.lowerBound])
        }

        // Songs that each last less, or more, than a few minutes.
        if let regex = try? NSRegularExpression(pattern: #"\b(moins|less|under|shorter|plus courte?s?|plus|more|over|longer|plus long(?:ue)?s?) (?:de |que |than |d )?(\d{1,2}) ?(?:min|mins|minutes?|mn)\b"#),
           let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let whole = Range(found.range, in: text), let sign = Range(found.range(at: 1), in: text), let amount = Range(found.range(at: 2), in: text).flatMap({ Int(text[$0]) }), (1...12).contains(amount) {
            if ["moins", "less", "under", "shorter"].contains(String(text[sign])) || text[sign].hasPrefix("plus court") { query.songMinutesTo = amount } else { query.songMinutesFrom = amount }
            described = parse.intent != nil || parse.asksToPlay || has(["sons", "songs", "chansons", "morceaux", "titres", "tracks"])
            text.removeSubrange(whole)
            text = text.replacingOccurrences(of: #"\b(qui durent|qui dure|durent|dure|that last|lasting|de duree)\b"#, with: "", options: .regularExpression).split(separator: " ").joined(separator: " ")
        }

        // How long it lasts: "de 1h", "45 minutes", "une heure et demie".
        if parse.intent != .sleepTimer {
            var length: Int?
            if let found = text.firstMatch(of: /\b(\d{1,2}) ?h(?:eures?|ours?|rs?)?(?: ?(\d{2}))?\b/) {
                length = (Int(found.1) ?? 0) * 60 + (found.2.flatMap { Int($0) } ?? 0)
                if text[found.range.upperBound...].hasPrefix(" et demi") { length! += 30 }
                text.removeSubrange(found.range)
            } else if let found = text.firstMatch(of: /\b(\d{1,3}) ?(?:min|mins|minutes?|mn)\b/) {
                length = Int(found.1)
                text.removeSubrange(found.range)
            } else if let range = text.range(of: #"\b(une demi ?heure|half an hour)\b"#, options: .regularExpression) {
                length = 30
                text.removeSubrange(range)
            } else if let range = text.range(of: #"\b(une heure|an hour|one hour)( et demie?| and a half)?\b"#, options: .regularExpression) {
                length = text[range].contains("demi") || text[range].contains("half") ? 90 : 60
                text.removeSubrange(range)
            }
            if let length, length > 0 {
                query.minutes = length
                if parse.intent == .createPlaylist || parse.asksToPlay { described = true }
            }
            text = text.split(separator: " ").joined(separator: " ")
        }
        let subjectTrigger = #"\b(qui (parlent|parle|evoquent|evoque|traitent|traite|racontent|raconte|mentionnent|mentionne|chantent|chante)( de| d| du| des| sur)?|(sons|chansons|morceaux|titres|musiques|trucs|playlist|mix) (sur|(a propos|au sujet) (de|d|du|des))|sur le (theme|sujet) (de|d|du|des)|en rapport avec|(that|which|who) (talk|talks|sing|sings|are|is) about|(talking|singing|songs|tracks|music|something|stuff|playlist|mix) about|mentioning|that mentions?|on the (theme|subject|topic) of|themed around|dealing with)\b"#
        // Not inside a playlist's own name ("Songs About Love").
        if query.about == nil, let trigger = text.range(of: subjectTrigger, options: .regularExpression),
           !playlists.contains(where: { playlist in
               let key = AssistantText.normalize(playlist.name)
               return key.contains(text[trigger]) && AssistantText.containsWords(text, key)
           }) {
            let articles: Set<Substring> = ["l", "la", "le", "les", "the", "a", "an", "un", "une", "de", "d", "du", "des", "my", "mon", "ma", "mes", "of"]
            let subjects = text[trigger.upperBound...]
                .split(separator: " ")
                .split { ["et", "and", "ou", "or"].contains($0) }
                .map { $0.drop { articles.contains($0) }.joined(separator: " ") }
                .filter { $0.split(separator: " ").contains { !Self.fillerWords.contains(String($0)) } }
            // "Danimaux", "lespace": the apostrophe is gone from what's read.
            let written = request.lowercased().folding(options: .diacriticInsensitive, locale: nil).replacingOccurrences(of: "’", with: "'")
            let whole = subjects.map { subject -> String in
                guard subject.count > 3, let first = subject.first, "dl".contains(first), written.contains("\(first)'\(subject.dropFirst())") else { return subject }
                return String(subject.dropFirst())
            }
            if let subjects = whole.nonEmpty {
                query.about = subjects
                parse.subjects = subjects
                described = true
                text = String(text[..<trigger.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
        }

        // The playlist named, longest name first ("Road trip 2" before "Road trip").
        for playlist in playlists.sorted(by: { $0.name.count > $1.name.count }) {
            let key = AssistantText.normalize(playlist.name)
            guard key.count >= 2, AssistantText.containsWords(text, key) else { continue }
            // "Été 2023" already made: asking for it again, or after another
            // summer, gives the dates.
            let spoken = ListeningDates(in: text)?.words
            if ListeningDates(in: key) != nil || (key.count == 4 && Int(key) != nil) {
                // The whole dates, when the name is only their year ("2023" in "l'été 2023").
                let dates = spoken.flatMap { AssistantText.containsWords($0, key) ? $0 : nil } ?? key
                let around = " \(text) ".replacingOccurrences(of: " \(dates) ", with: " ").split(separator: " ").map(String.init)
                if parse.intent == .createPlaylist || (parse.intent == nil && AssistantFollowUp.lightWords.isSuperset(of: around)) { continue }
            }
            parse.playlist = playlist.name
            remove(key)
            break
        }
        let renaming = has(["renomme", "renommer", "rename", "change le nom"])
        let namePattern = renaming ? #"\b(en|to|appelee|appele|nommee|called|named|intitulee)\s+(.+)$"# : #"\b(appelee|appele|nommee|called|named|intitulee|nom)\s+(.+)$"#
        if renaming || parse.intent == .createPlaylist, let range = text.range(of: namePattern, options: .regularExpression) {
            if renaming { parse.intent = .renamePlaylist }
            // The name ends where the songs start ("appelée Soirée avec du Queen").
            var words = Array(text[range].split(separator: " ").dropFirst())
            let rest = words.firstIndex { ["avec", "with", "qui", "that", "contenant", "containing", "pleine", "full"].contains($0) }.map { Array(words[$0...]) } ?? []
            words.removeLast(rest.count)
            let originalWords = request.split(separator: " ")
            if let start = originalWords.indices.last(where: { AssistantText.normalize(String(originalWords[$0])) == words.first.map(String.init) }) {
                let original = originalWords[start...].prefix(words.count).joined(separator: " ")
                parse.newName = original.trimmingCharacters(in: CharacterSet(charactersIn: "\"'«»“”.!?,").union(.whitespaces)).nonEmptyName
            }
            text = (String(text[..<range.lowerBound]) + " " + rest.joined(separator: " ")).trimmingCharacters(in: .whitespaces)
        }

        // "This song", "something like this".
        if has(["meme style", "meme genre", "meme vibe", "dans le meme style", "du meme genre", "similar", "like this", "like that", "comme ca", "dans le genre", "same vibe", "same style", "pareil", "similaire", "similaires"]) {
            query.likeNowPlaying = true
            described = true
        } else if has(["ce son", "cette chanson", "ce titre", "ce morceau", "this song", "this track", "current song", "celle ci", "celui ci", "cette musique"]) {
            query.nowPlaying = true
            described = true
        }

        // Artists, longest names first, as whole words.
        let candidates = Set(songs.flatMap { [LibraryIndex.artistName(for: $0), $0.artist] }).sorted { $0.count > $1.count }
        func takeArtists() -> [String] {
        var artistNames: [String] = []
        for name in candidates {
            let key = AssistantText.normalize(name)
            guard key.count >= 2, !Self.fillerWords.contains(key) else { continue }
            if AssistantText.containsWords(text, key) || (key.contains(" ") && AssistantText.containsWords(text, AssistantText.compact(key))) {
                if let display = artistNamesMatching(key: key), !artistNames.contains(display) { artistNames.append(display) }
                remove(key)
            }
        }
        // "Kanye" for Kanye West: a distinctive word of one artist's name.
        let remainingWords = Set(text.split(separator: " ").map(String.init)).subtracting(Self.fillerWords).subtracting(AssistantFollowUp.known)
        for word in remainingWords where word.count >= 4 && Int(word) == nil {
            let owners = candidates.filter { AssistantText.normalize($0).split(separator: " ").count > 1 && AssistantText.normalize($0).split(separator: " ").contains(Substring(word)) }
            let displays = Set(owners.compactMap { artistNamesMatching(key: AssistantText.normalize($0)) })
            if displays.count == 1, let display = displays.first, !artistNames.contains(display) {
                artistNames.append(display)
                remove(word)
            }
        }
        // "TMBG" for They Might Be Giants: the initials of a long name.
        let unreadWords = Set(text.split(separator: " ").map(String.init)).subtracting(Self.fillerWords)
        for word in unreadWords where word.count >= 3 && word.allSatisfy(\.isLetter) {
            let owners = candidates.filter { name in
                let words = AssistantText.normalize(name).split(separator: " ")
                return words.count >= 3 && String(words.compactMap(\.first)) == word
            }
            let displays = Set(owners.compactMap { artistNamesMatching(key: AssistantText.normalize($0)) })
            if displays.count == 1, let display = displays.first, !artistNames.contains(display) {
                artistNames.append(display)
                remove(word)
            }
        }
        return artistNames
        }
        // "Sans Stromae", "enlève ceux de TMBG", "except Queen".
        if let range = text.range(of: #"\b(sans|sauf|hors|except|without|excluding|enleve|enlever|retire|retirer|vire|pas de|plus de|no)( (les|ceux|celles|tout|tous|all|the|ones|songs?|sons?|by|from|de|d|du))*\b"#, options: .regularExpression), range.upperBound < text.endIndex {
            let whole = text
            let before = String(text[..<range.lowerBound])
            text = String(text[range.upperBound...])
            let excluded = takeArtists()
            if excluded.isEmpty {
                text = whole
            } else {
                query.excludeArtists = excluded
                text = (before + " " + text).trimmingCharacters(in: .whitespaces)
                // "Une playlist sans X" is described; alone, it changes the one before.
                described = parse.intent == .createPlaylist || parse.asksToPlay
            }
        }
        let artistNames = takeArtists()
        if !artistNames.isEmpty {
            query.artists = artistNames
            parse.artists = artistNames
            described = true
        }

        // Genres.
        var genres: [String] = []
        let genreWords = Set(genreKeys.values).union(AssistantText.genreSynonyms.keys).sorted { $0.count > $1.count }
        for key in genreWords where key.count >= 2 && AssistantText.containsWords(text, key) {
            for name in genreNames(matching: key) where !genres.contains(name) { genres.append(name) }
            remove(key)
        }
        if !genres.isEmpty {
            query.genres = genres
            described = true
        }

        // Albums, only when asked for by that word.
        if has(["album", "albums", "l album", "the album"]) {
            let albums = Set(songs.map(\.album)).sorted { $0.count > $1.count }
            for album in albums {
                let key = AssistantText.normalize(album)
                guard key.count >= 3, AssistantText.containsWords(text, key) else { continue }
                query.albums = (query.albums ?? []) + [album]
                remove(key)
                described = true
                if (query.albums?.count ?? 0) >= 3 { break }
            }
        }

        // When they were listened to, before the years songs came out.
        if let dates = ListeningDates(in: text) {
            parse.listening = dates
            query.playedFrom = SongQuery.day(dates.from)
            query.playedTo = SongQuery.day(dates.to)
            remove(dates.words)
            described = true
        }

        // Years.
        if let (from, to) = Self.years(in: text) {
            query.yearFrom = from
            query.yearTo = to
            described = true
        }

        // Order and amount.
        if has(["plus joues", "plus jouees", "plus ecoutes", "plus ecoutees", "most played", "top", "adores", "adorees", "favourites", "prefere", "preferee", "que j aime le plus", "favorite songs", "favoris", "favorites", "preferes", "preferees", "les plus", "classiques", "hits"]) {
            query.sort = .mostPlayed
        } else if has(["moins joues", "moins ecoutes", "least played"]) {
            query.sort = .leastPlayed
        } else if has(["jamais ecoute", "jamais ecoutes", "jamais joue", "jamais joues", "never played", "pas encore ecoute", "unplayed"]) {
            query.sort = .neverPlayed
        } else if has(["oublies", "oubliees", "oublie", "forgotten", "delaisses"]) {
            query.sort = .forgotten
        } else if has(["recemment ajoutes", "derniers ajouts", "derniers ajoutes", "recently added", "nouveautes", "quoi de neuf", "what s new", "whats new", "new additions", "derniers sons ajoutes", "ajoutes recemment"]) {
            query.sort = .recentlyAdded
        } else if has(["recemment joues", "recemment ecoutes", "recently played", "derniers ecoutes", "ecoute recemment"]) {
            query.sort = .recentlyPlayed
        } else if has(["surprise", "surprends", "surprends moi", "surprise me", "nimporte quoi", "nimporte lequel", "au pif", "anything"]) {
            query.sort = .random
            query.limit = 25
        } else if has(["aleatoire", "random", "au hasard", "melange", "mix", "shuffle", "selection"]) {
            query.sort = .random
            parse.shuffle = true
        } else if has(["plus long", "plus longs", "plus longue", "plus longues", "longest"]) {
            query.sort = .longest
        } else if has(["plus court", "plus courts", "plus courte", "plus courtes", "shortest"]) {
            query.sort = .shortest
        } else if has(["plus recents", "newest", "latest", "derniers sortis"]) {
            query.sort = .newest
        } else if has(["plus anciens", "oldest", "plus vieux"]) {
            query.sort = .oldest
        } else if has(["alphabetique", "alphabetical", "par titre", "by title", "de a a z", "a to z"]) {
            query.sort = .title
        }
        if has(["toutes les versions", "plusieurs versions", "plusieurs fois", "les redux", "reprises", "every version", "all versions", "all the versions", "several versions", "several times"]) {
            query.versions = true
        }
        if query.sort == nil, parse.listening != nil { query.sort = .mostPlayed }
        if let sort = query.sort, sort != .random {
            if parse.listening != nil {
                // The dates say it.
            } else if has(["semaine", "week", "7 jours", "7 days"]) {
                query.period = .week
            } else if has(["mois", "month", "30 jours", "30 days"]) {
                query.period = .month
            } else if has(["cette annee", "this year", "l annee", "the year", "12 mois", "12 months"]) {
                query.period = .year
            }
            described = described || [.mostPlayed, .leastPlayed, .neverPlayed, .forgotten, .recentlyAdded, .recentlyPlayed].contains(sort)
        }
        if query.sort == .longest || query.sort == .shortest {
            // "The longest song" is one; alone, "plus court" changes the ones before.
            if has(["son", "chanson", "morceau", "titre", "song", "track"]) { query.limit = 1 }
            described = described || (parse.asksToPlay || parse.intent != nil) && has(["le", "la", "les", "mon", "ma", "mes", "the", "my"])
        }
        if query.sort == .random, !described {
            // "A random selection" of the whole library.
            described = parse.asksToPlay || parse.intent == .createPlaylist
        }
        if let limit = Self.firstNumber(in: text, before: ["titres", "titre", "sons", "son", "chansons", "chanson", "morceaux", "morceau", "songs", "song", "tracks", "track"])
            ?? Self.number(after: "top", in: text) {
            query.limit = min(limit, 500)
        } else if let found = text.firstMatch(of: /\b(?:que|juste|seulement|uniquement|only|just) (?:les |the )?(?:first |premiers |premieres )?(\d{1,3})\b/) {
            query.limit = Int(found.1)
        } else if let found = text.firstMatch(of: /\b(\d{1,3}) (?:dentre|seulement|only|of (?:them|these|those)|max|maximum)\b/) {
            query.limit = Int(found.1)
        }
        if has(["sans paroles", "sans les paroles", "instrumental", "instrumentale", "instrumentaux", "no lyrics", "without lyrics", "no vocals"]) {
            query.withLyrics = false
        } else if has(["avec paroles", "avec les paroles", "with lyrics", "lyrics"]) {
            query.withLyrics = true
        }

        // A playlist's songs, when it's what to play.
        if let playlist = parse.playlist, !described, ![.addToPlaylist, .removeFromPlaylist, .renamePlaylist, .deletePlaylist, .createPlaylist].contains(parse.intent),
           parse.asksToPlay || [.playNext, .playLater].contains(parse.intent) {
            query.playlists = [playlist]
            described = true
        }

        // Song titles: what's left that names one.
        if !described || (query.artists != nil && query.sort == nil && query.yearFrom == nil && query.genres == nil) {
            let leftover = text.split(separator: " ").map(String.init).filter { !Self.fillerWords.contains($0) }.joined(separator: " ")
            var titles: [String] = []
            var pool = songs
            if let artists = query.artists { pool = pool.filter { artists.contains(LibraryIndex.artistName(for: $0)) || artists.contains($0.artist) } }
            for song in pool.sorted(by: { $0.title.count > $1.title.count }) {
                let key = AssistantText.normalize(song.title)
                guard key.count >= 3, Int(key) == nil, !titles.contains(song.title) else { continue }
                // One-word titles only when they're all that's left. A longer
                // one as written, or without its small words ("Come Back And
                // Join The Human Race": "and" and "the" are gone from what's left).
                let shortKey = key.split(separator: " ").map(String.init).filter { !Self.fillerWords.contains($0) }.joined(separator: " ")
                let matches = key.contains(" ")
                    ? AssistantText.containsWords(text, key) || (shortKey.contains(" ") && AssistantText.containsWords(leftover, shortKey))
                    : leftover == key
                if matches {
                    titles.append(song.title)
                    if titles.count >= 5 { break }
                }
            }
            if !titles.isEmpty {
                query.titles = titles
                described = true
            }
        }

        // How they feel, once no title or artist was named by those words.
        if query.titles == nil {
            let calm = ["calme", "calmes", "doux", "douce", "douces", "tranquille", "tranquilles", "chill", "relax", "relaxant", "relaxante", "dormir", "endormir", "sommeil", "triste", "tristes", "pleurer", "deprimer", "melancolique", "melancoliques", "sad", "cry", "crying", "sleep", "sleeping", "calm", "calmer", "study", "studying", "etudier", "reviser", "concentrer", "quiet", "slow", "quitte", "quittee", "largue", "larguee", "rupture", "deprime", "chagrin", "breakup", "heartbroken", "nostalgique", "posee", "pose", "mellow"]
            let lively = ["energique", "energiques", "energie", "courir", "course", "footing", "jogging", "sport", "muscu", "danser", "danse", "fete", "bouge", "bouger", "peche", "workout", "running", "run", "party", "dance", "dancing", "hype", "energetic", "energy", "upbeat", "bourrin", "bourrins", "enerve", "vener", "pogo", "joyeux", "joyeuse", "gai", "happy", "motivant", "motivants", "motivante", "motiver", "reveiller", "fast"]
            let mood: SongMood? = has(calm) ? .calm : has(lively) ? .energetic : nil
            if let mood {
                // "Moins triste", "trop triste": the other way.
                query.mood = has(["moins", "less", "trop", "too"]) && !has(["pas trop", "not too"]) ? (mood == .calm ? .energetic : .calm) : mood
                (calm + lively).forEach(remove)
                // "Plus calme" alone changes the songs before.
                if parse.intent != nil || parse.asksToPlay || has(["sons", "songs", "musique", "musiques", "chansons", "morceaux", "titres", "tracks"]) { described = true }
            }
        }

        // Nothing named exactly: a misheard or misspelled artist or title.
        let leftoverWords = text.split(separator: " ").map(String.init).filter { !Self.fillerWords.contains($0) }
        parse.leftover = leftoverWords
        let leftover = leftoverWords.joined(separator: " ")
        if !described, !leftover.isEmpty, parse.asksToPlay || [.playNext, .playLater, .open].contains(parse.intent) {
            let artistKeys = Array(Set(candidates.map(AssistantText.normalize)))
            if let key = AssistantText.match(leftover, in: artistKeys).first, let display = artistNamesMatching(key: key) {
                query.artists = [display]
                parse.artists = [display]
                described = true
            } else {
                let titleKeys = Array(Set(songs.map { AssistantText.normalize($0.title) }))
                let titles = AssistantText.match(leftover, in: titleKeys).prefix(3)
                if !titles.isEmpty, titles.allSatisfy({ $0.count >= 3 }) {
                    query.titles = Array(titles)
                    described = true
                } else {
                    parse.unknown = leftover
                }
            }
        }

        parse.query = described ? query : nil
        parse.partial = query
        return parse
    }

    private func artistNamesMatching(key: String) -> String? {
        songs.first { AssistantText.normalize(LibraryIndex.artistName(for: $0)) == key }.map(LibraryIndex.artistName(for:))
            ?? songs.first { AssistantText.normalize($0.artist) == key }.map(LibraryIndex.artistName(for:))
    }

    /// Words that never name a song or an artist by themselves.
    static let fillerWords: Set<String> = [
        "joue", "jouer", "moi", "mets", "met", "lance", "passe", "du", "de", "des", "la", "le", "les", "un", "une", "et", "a", "au", "aux", "en",
        "play", "me", "some", "the", "a", "an", "and", "of", "by", "from", "please", "stp", "svp", "s", "il", "te", "plait", "musique", "music",
        "son", "sons", "song", "songs", "titre", "titres", "chanson", "chansons", "morceau", "morceaux", "track", "tracks", "je", "veux", "j", "ai",
        "envie", "ecouter", "maintenant", "now", "truc", "trucs", "quelque", "chose", "something", "peu", "bit", "little", "ma", "mon", "mes",
        "my", "ta", "ton", "tes", "your", "sur", "on", "dans", "in", "with", "avec", "pour", "for", "this", "that", "ce", "cette", "ca", "it",
        "band", "group", "groupe", "artiste", "artist", "dj", "mc",
        "ajoute", "ajouter", "rajoute", "add", "put", "retire", "retirer", "enleve", "enlever", "supprime", "remove", "take", "out",
        "vas", "y", "balance", "playlist", "la playlist", "file", "queue", "to", "at", "ensuite", "apres", "next", "later", "fin", "end"
    ]

    /// "les années 90", "the 2000s", "de 2015 à 2018", "depuis 2010", "avant 2000", "de 2001".
    static func years(in text: String) -> (Int?, Int?)? {
        func capture(_ pattern: String) -> [Int]? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).flatMap { Int(text[$0]) } }
        }
        func decade(_ value: Int) -> Int {
            value < 100 ? (value >= 30 ? 1900 + value : 2000 + value) : value
        }
        if let values = capture(#"\b(19\d\d|20\d\d)\s+(?:a|au|to|et|and|jusqu a|until|through)\s+(19\d\d|20\d\d)\b"#) ?? capture(#"\b(?:entre|between|de|from)\s+(19\d\d|20\d\d)\s+(19\d\d|20\d\d)\b"#),
           values.count == 2 {
            return (min(values[0], values[1]), max(values[0], values[1]))
        }
        if let values = capture(#"\b(?:annees|annee|decennie)\s+(\d0|19\d0|20\d0)\b"#) ?? capture(#"\b(\d0|19\d0|20\d0)\s*s\b"#)
            ?? capture(#"\b(?:the|des)\s+(\d0|19\d0|20\d0)\b"#), let value = values.first {
            let start = decade(value)
            return (start, start + 9)
        }
        let decadeWords = ["seventies": 1970, "eighties": 1980, "nineties": 1990, "sixties": 1960]
        for (word, start) in decadeWords where AssistantText.containsWords(text, word) { return (start, start + 9) }
        if let values = capture(#"\b(?:depuis|since|after|apres|a partir de)\s+(19\d\d|20\d\d)\b"#), let value = values.first {
            return (value, nil)
        }
        if let values = capture(#"\b(?:avant|before)\s+(19\d\d|20\d\d)\b"#), let value = values.first {
            return (nil, value - 1)
        }
        if let values = capture(#"\b(19\d\d|20\d\d)\b"#), let value = values.first {
            return (value, value)
        }
        return nil
    }

    static func firstNumber(in text: String, before units: [String]) -> Int? {
        let words = text.split(separator: " ").map(String.init)
        for index in words.indices.dropLast() where units.contains(words[index + 1]) {
            if let value = Int(words[index]) ?? Self.numberWords[words[index]] { return value }
        }
        // "20min", "2h"
        for word in words {
            for unit in units where word.hasSuffix(unit) && word.count > unit.count {
                if let value = Int(word.dropLast(unit.count)) { return value }
            }
        }
        return nil
    }

    static func number(after word: String, in text: String) -> Int? {
        let words = text.split(separator: " ").map(String.init)
        guard let index = words.firstIndex(of: word), index + 1 < words.count else { return nil }
        return Int(words[index + 1]) ?? numberWords[words[index + 1]]
    }

    static let numberWords: [String: Int] = [
        "un": 1, "une": 1, "deux": 2, "trois": 3, "quatre": 4, "cinq": 5, "six": 6, "sept": 7, "huit": 8, "neuf": 9, "dix": 10,
        "quinze": 15, "vingt": 20, "trente": 30, "quarante": 40, "cinquante": 50, "cent": 100,
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "ten": 10, "fifteen": 15, "twenty": 20, "thirty": 30, "fifty": 50, "hundred": 100
    ]
}

private extension String {
    var nonEmptyName: String? { isEmpty ? nil : self }
}
