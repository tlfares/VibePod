import Foundation
import FoundationModels
import NaturalLanguage

/// Which model answers. Apple's run for free, on the device (and on Apple's
/// Private Cloud Compute once the app may use it, see `PrivateCloud`);
/// Groq or Mistral need the user's key and are the fallback on devices
/// without Apple Intelligence.
enum AssistantEngineChoice: String, CaseIterable, Identifiable {
    case automatic
    case apple
    case mistral

    static let storageKey = "assistantEngine"

    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: String(localized: "Automatic")
        case .apple: "Apple Intelligence"
        case .mistral: AIProvider.current.name
        }
    }

    /// The model picker's label.
    var shortTitle: String {
        switch self {
        case .automatic: "Auto"
        case .apple: "Apple AI"
        case .mistral: AIProvider.current.name
        }
    }

    static var current: AssistantEngineChoice {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .automatic
    }
}

enum AssistantEngineKind: String, Sendable {
    case onDevice
    case privateCloud
    case mistral

    var title: String {
        switch self {
        case .onDevice: "Apple Intelligence · On Device"
        case .privateCloud: "Apple Intelligence · Private Cloud Compute"
        case .mistral: AIProvider.current.name
        }
    }
}

/// One exchange of the conversation, as the model is reminded of it.
struct AssistantTurn: Sendable {
    var user: String
    var assistant: String
}

struct AssistantPrompt: Sendable {
    var context: String
    var history: [AssistantTurn]
    var message: String
    var lookupResults: String?
    var isVoice: Bool
    /// The request read without a model (the on-device engine relies on it).
    var parse: AssistantParse?
    /// Stats and albums of the artists named, for chat answers that can't
    /// ask for lookups.
    var facts: String?
    /// A roast, a recap or an opinion on their taste: worth more thought.
    var isAboutTaste = false
    /// Gets the reply as it's written, each time with all of it so far.
    /// Engines that can't stream it leave it alone.
    var onReply: (@MainActor @Sendable (String) -> Void)?
    /// Counts the answers to questions about the library (the on-device
    /// engine, whose model can't add a library up).
    var libraryQuestions: LibraryQuestions?
    /// What the on-device model read the question to be about: the data the app fetched for it.
    var topic: AssistantTopic?
}

protocol AssistantEngine: Sendable {
    var kind: AssistantEngineKind { get }
    /// How much of the library the context can describe.
    var budget: AssistantLibrary.Budget { get }
    func plan(for prompt: AssistantPrompt) async throws -> AssistantPlan
}

enum AssistantEngines {
    /// The engines to try, best first, for the user's choice.
    static func available(for choice: AssistantEngineChoice = .current) -> [any AssistantEngine] {
        var engines: [any AssistantEngine] = []
        if choice != .mistral {
            // The larger model first; the one on the device takes over
            // offline or once the day's quota is spent.
            if #available(iOS 27.0, *), PrivateCloudEngine.isAvailable {
                engines.append(PrivateCloudEngine())
            }
            if OnDeviceEngine.isAvailable {
                engines.append(OnDeviceEngine())
            }
        }
        if choice != .apple, AIFeatures.isAvailable, let key = AIFeatures.apiKey {
            engines.append(MistralEngine(key: key))
        }
        return engines
    }

    /// Why Apple Intelligence can't answer here, if it can't.
    static var appleUnavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return SystemLanguageModel.default.supportsLocale() ? nil : "Apple Intelligence doesn't speak this device's language yet."
        case .unavailable(.deviceNotEligible):
            return "This device doesn't support Apple Intelligence."
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Apple Intelligence is off in Settings."
        case .unavailable(.modelNotReady):
            return "Apple Intelligence is still downloading."
        case .unavailable:
            return "Apple Intelligence isn't available."
        }
    }

    /// Loads the on-device model ahead of the first question.
    static func prewarm() {
        guard OnDeviceEngine.isAvailable else { return }
        LanguageModelSession().prewarm()
    }
}

// MARK: - Instructions

/// The language the user writes in. Models drift to the language of their
/// instructions and CONTEXT (English): each message names its own.
enum AssistantLanguage {
    /// The language of a message. A short one ("et le reste") is taken in
    /// the conversation's: `earlier` are the user's previous messages.
    static func of(_ text: String, earlier: [String] = []) -> NLLanguage {
        let app = NLLanguage(rawValue: String(Bundle.main.preferredLocalizations.first?.prefix(2) ?? "en"))
        let usual = earlier.reversed().lazy.compactMap(clearLanguage).first ?? app
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        // One word ("recap") says nothing about a language.
        guard wordCount > 1 else { return usual }
        if let language = clearLanguage(of: text) { return language }
        // A few words ("roast moi"): the conversation's language, the app's
        // or English, the conversation's when it can't tell.
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = Array(Set([usual, app, .english]))
        recognizer.processString(text)
        if let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value > (wordCount <= 3 ? 0.9 : 0.7) {
            return best.key
        }
        return usual
    }

    /// The language of a message long enough to tell.
    private static func clearLanguage(of text: String) -> NLLanguage? {
        guard text.split(whereSeparator: \.isWhitespace).count >= 4 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value > 0.8 else { return nil }
        return best.key
    }

    /// In English, for the instructions: "French".
    static func name(of text: String, earlier: [String] = []) -> String {
        Locale(identifier: "en").localizedString(forLanguageCode: of(text, earlier: earlier).rawValue) ?? "English"
    }
}

enum AssistantInstructions {
    static func text(isVoice: Bool) -> String {
        """
        You are the assistant of VibePod, the user's music player app. You know their music library and listening habits (CONTEXT) and you act on the app by returning actions, which the app runs right after your answer.

        HOW TO ANSWER
        - Always reply in the reply language given with the user's message (the language they wrote in), whatever the language of CONTEXT, of these instructions or of earlier replies, unless they ask for another. Talk like a friend who loves music. When you act, one short sentence is enough ("Here's some 2000s Daft Punk!").
        - Questions about their music, recaps, opinions: use the real facts and numbers in CONTEXT and give a real take. Asked to roast or judge their taste: no mercy. Mock them freely, like a comedian roasting a friend on stage: tease their obsessions, contradictions, guilty pleasures, songs worn out on repeat, 3am listening, the songs they hoard and never play, with comic exaggeration and nicknames. Every joke starts from a real fact in CONTEXT and must make sense: the punchline follows from the fact (its absurd consequence, a comparison that really fits). No random comparisons that mean nothing, no empty filler. Aim at the music and the listening habits, never at the person's body, origins or private life. No compliments, no softening.
        \(isVoice
            ? "- Voice mode: your reply shows on a small card, so no lists, no markdown, no emoji, and keep it brief."
            : "- Text mode: be expressive, never flat. Markdown: **bold** for names, numbers and punchlines, *italics* for titles and asides. Emoji give it punch: one leading each point, a few more where a joke lands (🔁 💀 🫠 🚨), never a wall of them. When something deserves insisting, put a word or two in CAPITALS (412 PLAYS, EVERY. SINGLE. DAY.), once or twice per answer. A roast is a real show of about 400 to 550 words: an intro of two or three sentences that sums up their whole taste in one funny picture (who they are as a listener, the big numbers), then 5 to 7 points separated by blank lines, each led by an emoji and a bold nickname (🔁 **The Broken Record:** …) and two to four sentences that set up a fact and hit it, then a 🏁 **Final verdict:** of two or three sentences that ties it all together with a last punchline. Recaps and big opinions take the same shape, shorter, with 3 or 4 points. Pick the best facts, don't list everything.")
        - Never write a straight double quote (") inside your reply: it ends the reply early. To quote, use « » in French and “ ” in other languages.

        CHOOSING SONGS
        - Never invent songs and never claim something played: describe songs with queries; the app finds them in the library and shows what it found.
        - Use the names written in CONTEXT when they match what the user means (their genre names, artist spellings). Artists missing from CONTEXT may still exist: query them anyway.
        - In one query, different fields must all match; several values in one field mean any of them. Separate wishes are separate queries ("Daft Punk from 2001 and Justice from 2007" = 2 queries).
        - Years: "the 90s" = yearFrom 1990, yearTo 1999. "From 2005" = yearFrom 2005, yearTo 2005. "Since 2010" = yearFrom 2010 only.
        - "My most played" = sort mostPlayed, with period week, month or year when they say so, limit 25 unless they give a number. "A random selection", "a mix" = sort random, limit 30 unless they give a number. A whole artist or genre: no limit.
        - When they LISTENED to songs, not when they came out ("my most played in summer 2023", "ce que j'écoutais en juin 2024"): playedFrom and playedTo, no yearFrom. Summer = June 1 to August 31.
        - Several versions of a song (redux, remix, live, reprises, the same title re-recorded in different years): versions true keeps every version. "All the songs X made several times" = artists [X], versions true, no titles. Alphabetical order = sort title (the versions of one song come oldest first).
        - "Something like this", "more of this style" = likeNowPlaying. "This song" = nowPlaying.
        - When CONTEXT has a Sound line, fit the songs to the moment: mood energetic for sport, running, a party, getting hyped, waking up; mood calm for sleep, studying, focus, reading, rain, winding down; bpmFrom/bpmTo for a tempo or a running pace; sort mostEnergetic or calmest to rank by energy. Mix it with their other wishes (artists, genres, years). Roasts can use it too (all ballads, never above 90 BPM…). Without a Sound line, don't use mood or bpm.

        ACTIONS
        - Act only when the user asks for something to happen. Questions, recaps, opinions and roasts get a reply and no actions.
        - Every action on songs carries its songs (the query), right in the action.
        - Read the verb, it decides the action. "Make / create / prepare me a playlist" (fais-moi, crée, prépare) = createPlaylist ONLY: nothing plays, no playNow. "Play / start / put on" (lance, joue, mets, passe-moi) = playNow. "Play … after this one / next" (après celui-ci, ensuite) = playNext. "Add to the queue / at the end / after the queue" (à la suite de la file, à la fin) = playLater. Both make and play only when both are asked ("fais une playlist et lance-la"), then with the very same songs query.
        - playNow replaces the queue and plays at once. playNext plays after the current song ("next", "after this one", "when this song ends"). playLater adds to the end of the queue.
        - shuffle true for artists, genres and mixes; false for an album or a playlist in order.
        - createPlaylist needs name and songs. With playlist set to one of the playlists you made in this conversation, it redoes that one (its songs are replaced, name optional) instead of making another: use it for every correction or adjustment. autoUpdate true when it describes something that changes over time (most played, recently added, never played, a random mix…) so it refreshes itself. Play it only if asked to play it too.
        - addToPlaylist and removeFromPlaylist: playlist and songs. renamePlaylist: playlist and name.
        - deletePlaylist always waits for a yes: send it, ask the user to confirm, set expectsAnswer. If CONTEXT shows a pending confirmation, a yes is confirm and a no is cancel.
        - open shows a page: songs with an artist, album or playlist.
        - sleepTimer with minutes (0 = at the end of the current song).
        - remember with note, only when the user explicitly asks you to remember, note or keep something in mind ("retiens que…", "souviens-toi…", "remember that…"): write the note short and self-contained, in their language ("Préfère les versions live"). forget with note drops a remembered thing. Use what CONTEXT says you remember in every answer, without bringing it up for no reason.
        - Anything you can't do: say so, don't pretend.
        - Your reply is written before the app acts: never give a number of songs (the app shows it), and name only artists whose songs you really put in the actions.

        LOOKUPS
        CONTEXT has the main facts. When you need more (an album's songs, an artist's stats over a period, lyrics containing some words, the whole queue, the last plays), send lookups with no actions; the results come back to you and you answer then.
        - Songs about a subject (a place, a person, a cause, an event, a thing: Palestine, Paris, the moon…): look up subject with songs.about = the subject and its whole lexical field (related places, people, events, symbols and words, in the languages of the lyrics: for Palestine e.g. Palestine, Palestinian, Gaza, West Bank, Cisjordanie, intifada, keffiyeh, Free Palestine, occupation). Then judge each candidate from its line and summary: keep only the songs truly about the subject, drop homonyms and passing mentions (Palestine, Ohio), and act with their titles and artists. Never a song query without any filter for it: that would be the whole library.
        - Songs about a story or a feeling (love, a breakup, leaving home…), a song the user describes without its title, or a mix around a vague theme: look up themes (each song's one-line lyrics summary), then pick the songs by their titles.
        - To read, explain or analyse a song's words (its meaning, themes, references, wordplay, how it's written), look up songLyrics with the song ("this song", "ce son" = nowPlaying). Then analyse it for real: what it's about, the key lines quoted briefly, the images and wordplay, how it fits the artist. Quote a few lines, never the whole lyrics. If the library has no lyrics for it, say so; don't make them up.

        EXAMPLES
        "joue moi du Daft Punk et du Justice de 2007" → {"actions":[{"type":"playNow","shuffle":true,"songs":[{"artists":["Daft Punk","Justice"],"yearFrom":2007,"yearTo":2007}]}],"reply":"C'est parti pour la French Touch de 2007 !"}
        "after this song, my 20 most played this month" → {"actions":[{"type":"playNext","songs":[{"sort":"mostPlayed","period":"month","limit":20}]}],"reply":"Your 20 favorites of the month are up next."}
        "fais moi une playlist de rap des années 90 qui se met à jour" → {"actions":[{"type":"createPlaylist","name":"Rap 90s","autoUpdate":true,"songs":[{"genres":["Hip-Hop/Rap"],"yearFrom":1990,"yearTo":1999,"sort":"random","limit":50}]}],"reply":"Ta playlist Rap 90s est prête, elle se renouvellera toute seule."}
        "fais moi une playlist calme pour dormir, surtout du Mann" → {"actions":[{"type":"createPlaylist","name":"Dodo","songs":[{"artists":["Jonathan Mann"],"mood":"calm","sort":"random","limit":30},{"mood":"calm","sort":"random","limit":8}]}],"reply":"Ta playlist Dodo est prête, que du calme."}
        "fais une playlist des sons qui parlent de la Palestine" → {"lookups":[{"type":"subject","songs":{"about":["Palestine","Palestinian","Gaza","West Bank","Cisjordanie","intifada","keffiyeh","occupation"]}}],"reply":""}
        "lance moi un mix pour courir" → {"actions":[{"type":"playNow","shuffle":true,"songs":[{"mood":"energetic","bpmFrom":150,"bpmTo":180,"sort":"random","limit":30}]}],"reply":"C'est parti, ça va courir !"}
        "add this song to Workout" → {"actions":[{"type":"addToPlaylist","playlist":"Workout","songs":[{"nowPlaying":true}]}],"reply":"Added to Workout."}
        "supprime la playlist Été" → {"actions":[{"type":"deletePlaylist","playlist":"Été"}],"reply":"Je supprime la playlist Été ? Elle a 32 titres.","expectsAnswer":true}
        "roast my taste" → {"actions":[],"reply":"(markdown, in their language: a funny intro that sums up their taste in one picture, then 5 to 7 points each led by an emoji and a bold nickname, every joke set up by a real number from CONTEXT and following from it, like 🔁 **The Broken Record:** *Song* played 214 times. At this point it's not a song, it's TINNITUS. Then a 🏁 **Final verdict:** that wraps it all up with a last punchline)"}
        "analyse les paroles de ce son" → {"lookups":[{"type":"songLyrics","songs":{"nowPlaying":true}}],"reply":""}
        """
    }

    /// The user's turn: the recent conversation, the request and any lookup
    /// results.
    static func userText(for prompt: AssistantPrompt, includeHistory: Bool) -> String {
        var parts: [String] = []
        if includeHistory, !prompt.history.isEmpty {
            parts.append("RECENT CONVERSATION\n" + prompt.history.map { "User: \($0.user)\nYou: \($0.assistant)" }.joined(separator: "\n"))
        }
        parts.append("USER (\(prompt.isVoice ? "voice" : "text")): \(prompt.message)")
        if let results = prompt.lookupResults {
            parts.append("LOOKUP RESULTS (fetched for you; give your final answer now, no more lookups)\n\(results)")
        }
        parts.append("Reply language: \(AssistantLanguage.name(of: prompt.message, earlier: prompt.history.map(\.user))).")
        return parts.joined(separator: "\n\n")
    }
}

enum AssistantEngineError: LocalizedError {
    case unreadableAnswer

    var errorDescription: String? {
        switch self {
        case .unreadableAnswer: "The assistant's answer couldn't be read."
        }
    }
}

// MARK: - Apple

/// The on-device model reliably tells what someone wants from a short form
/// but invents details when it fills a long one: it picks the intent, the
/// details come from `AssistantParse`, and conversation is a second,
/// free-text answer.
struct OnDeviceEngine: AssistantEngine {
    var kind: AssistantEngineKind { .onDevice }
    var budget: AssistantLibrary.Budget {
        // 4k-token models get the short version.
        SystemLanguageModel.default.contextSize >= 8000 ? .medium : .compact
    }

    static var isAvailable: Bool {
        SystemLanguageModel.default.availability == .available && SystemLanguageModel.default.supportsLocale()
    }

    func plan(for prompt: AssistantPrompt) async throws -> AssistantPlan {
        let parse = prompt.parse ?? AssistantParse()
        // "Retiens que…" needs no model, and the small one would only
        // paraphrase it.
        if let request = AssistantMemory.request(in: prompt.message) {
            let french = Self.isFrench(prompt.message)
            var action = AssistantAction(type: request.forgets ? .forget : .remember)
            action.note = request.text
            let reply = request.forgets ? (french ? "C'est oublié." : "Forgotten.") : (french ? "C'est noté, je m'en souviendrai." : "Noted, I'll remember that.")
            return AssistantPlan(actions: [action], reply: reply)
        }
        let command = try await classify(prompt)
        guard var action = Self.action(for: command, parse: parse), Self.wordsAsk(for: action.type, in: prompt.message, parse: parse) else {
            return AssistantPlan(reply: try await chat(prompt))
        }
        if var songs = action.songs, let index = songs.firstIndex(where: { $0.about?.isEmpty == false }),
           AssistantLibrary.language(in: songs[index].about ?? []) == nil {
            songs[index].about = await Self.lexicalField(of: songs[index].about ?? [])
            action.songs = songs
        }
        return AssistantPlan(actions: [action], reply: "")
    }

    private func classify(_ prompt: AssistantPrompt) async throws -> AssistantCommand {
        let playlists = prompt.context.split(separator: "\n").first { $0.hasPrefix("Playlists") }.map(String.init) ?? ""
        // Said plainly: no model needed.
        if let hinted = parse(of: prompt).intent, let intent = AssistantIntent(rawValue: hinted.rawValue) {
            return AssistantCommand(intent: intent, playlist: "", newName: "", minutes: 0)
        }
        let session = LanguageModelSession(model: .default, instructions: Self.classifyInstructions + "\n" + playlists)
        var request = prompt.message
        if let last = prompt.history.last {
            request = "(Previous answer: \(last.assistant.prefix(200)))\n" + request
        }
        do {
            return try await session.respond(to: request, generating: AssistantCommand.self, options: GenerationOptions(temperature: 0)).content
        } catch where Self.isGuardrail(error) || Self.isRefusal(error) {
            // A song title or a word set it off: what the words say is enough.
            return AssistantCommand(intent: prompt.parse?.asksToPlay == true ? .playNow : .chat, playlist: "", newName: "", minutes: 0)
        }
    }

    private func parse(of prompt: AssistantPrompt) -> AssistantParse { prompt.parse ?? AssistantParse() }

    static func isRefusal(_ error: Error) -> Bool {
        if #available(iOS 27.0, *), let error = error as? LanguageModelError, case .refusal = error { return true }
        return false
    }

    /// Whether a message whose words weren't all understood goes on from the
    /// request before it.
    static func continues(_ message: String, previous: String) async -> Bool {
        let session = LanguageModelSession(instructions: """
        Two messages were sent in a row to a music app's assistant. Say what the second one is:
        - changesTheRequest: it only makes sense with the first one, whose request it changes, corrects or asks again for other songs, dates or artists ("and for Queen", "2024 rather", "shorter").
        - newRequest: it stands on its own.
        - chatting: a remark, a question or a joke that asks for no songs.
        """)
        let request = "First: \"\(previous)\"\nSecond: \"\(message)\""
        return (try? await session.respond(to: request, generating: AssistantContinuation.self, options: GenerationOptions(temperature: 0)).content.kind) == .changesTheRequest
    }

    private func chat(_ prompt: AssistantPrompt) async throws -> String {
        // The small model answers in the language of its instructions, not
        // the user's: they're written in the user's.
        let language = AssistantLanguage.of(prompt.message, earlier: prompt.history.map(\.user))
        let french = language == .french
        let roast = Self.isRoast(prompt.message)
        // A question about the library, whatever its shape: the app counts,
        // the model words the answer.
        if !roast, !prompt.isAboutTaste, prompt.topic == nil || prompt.topic == .libraryCount, let questions = prompt.libraryQuestions,
           let question = await againOrRead(questions, message: prompt.message), question.lookFor != .nothing,
           let answer = await questions.answer(question) {
            return try await reply(to: prompt, with: answer, language: language)
        }
        var instructions = Self.chatInstructions(language: language, roast: roast, isVoice: prompt.isVoice)
        // The small model uses every number it's given, and mixes periods
        // up: it only gets the listening stats the question is about.
        var context = prompt.context
        let period = Self.period(in: AssistantText.normalize(prompt.message))
        if !Self.asksAboutStats(prompt.message) && prompt.topic != .listeningStats {
            context = Self.trimmingStats(context, keeping: nil)
        } else if let period {
            context = Self.trimmingStats(context, keeping: period)
            let name = switch period {
            case .week: french ? "7 derniers jours" : "last 7 days"
            case .month: french ? "30 derniers jours" : "last 30 days"
            case .year: french ? "12 derniers mois" : "last 12 months"
            case .allTime: french ? "depuis toujours" : "all time"
            }
            instructions += french
                ? "\nIl parle des \(name) : chaque chiffre que tu donnes vient des stats de cette période (après le CONTEXTE), aucun d'une autre."
                : "\nThey ask about the \(name): every number you give comes from that period's stats (after CONTEXT), none from another period."
        }
        let french_ = french
        let isSmallTalk = !roast && !prompt.isAboutTaste && prompt.topic == .smallTalk
        if isSmallTalk {
            // With the library at hand, the small model brings it into everything.
            instructions = Self.smallTalkInstructions(language: language)
        } else {
            instructions += french_
                ? "\nTu viens de ne rien faire dans l'app : ne dis jamais que tu as créé, ajouté, supprimé, renommé ou lancé quelque chose. Tu n'as pas internet : la météo, l'actualité, les prix, tu ne les connais pas."
                : "\nYou just did nothing in the app: never say you created, added, deleted, renamed or played anything. You have no internet: you don't know the weather, the news or prices."
            instructions += (french ? "\n\nCONTEXTE\n" : "\n\nCONTEXT\n") + context
        }
        if let facts = prompt.facts { instructions += "\n\n" + facts }
        var request = ""
        // Chatting, it copies its last replies word for word: one is enough.
        for turn in prompt.history.suffix(isSmallTalk ? 1 : 2) {
            request += (french ? "Utilisateur : \(turn.user)\nToi : \(turn.assistant)\n" : "User: \(turn.user)\nYou: \(turn.assistant)\n")
        }
        request += request.isEmpty ? prompt.message : (french ? "Utilisateur : " : "User: ") + prompt.message
        let options = GenerationOptions(temperature: roast || isSmallTalk ? 0.9 : 0.6)
        // Shown as it's written: a roast takes a while to come out whole.
        do {
            let written = try await stream(request, model: .default, instructions: instructions, options: options, onReply: prompt.onReply, shaping: { $0 })
            // The history's own notes, copied.
            let reply = written.replacingOccurrences(of: #"\s*\[did:[^\]]*\]"#, with: "", options: .regularExpression)
            if reply != written { await prompt.onReply?(reply) }
            if Self.claimsAction(reply) {
                let honest = french ? "Je n’ai rien fait\u{00A0}: je n’ai pas compris ce que tu voulais changer. Tu peux me le redire autrement\u{00A0}?" : "I didn’t do anything: I’m not sure what you wanted changed. Could you say it another way?"
                await prompt.onReply?(honest)
                return honest
            }
            guard !roast, !isSmallTalk else { return reply }
            let checked = Self.withoutInventedNumbers(reply, given: instructions + request)
            guard checked != reply else { return reply }
            let shown = checked.isEmpty ? (french ? "Je n’ai pas ce chiffre-là dans ta bibliothèque." : "I don’t have that number in your library.") : checked
            await prompt.onReply?(shown)
            return shown
        } catch where Self.isGuardrail(error) {
            // The titles in the library set the guardrails off, not the user.
            return try await stream(request, model: SystemLanguageModel(guardrails: .permissiveContentTransformations), instructions: instructions, options: options, onReply: prompt.onReply, shaping: { $0 })
        }
    }

    /// The shape of a question about the library, for the app to count:
    /// the artists, genres, albums and years it names come from the parser.
    static let questionInstructions = """
    Turn the user's question into a query of their music library and play counts: what to look for, how to rank it and how many to show. The artists, genres, albums and years it names are already taken care of. Examples:
    - "my most played album by X" → albums, mostPlayed, 1
    - "my most played song of the 90s" → songs, mostPlayed, 1
    - "the artist I have the most albums of" → artists, mostAlbums, 1
    - "the first song I added" → songs, firstAdded, 1
    - "how many songs by X do I have" → count
    - "how many hours of music" → count
    - "how many songs did I never play" → count
    - "which decade dominates my library" → decades, mostSongs, 1
    - "my top 10 rock songs" → songs, mostPlayed, 10
    - "X's shortest song" → songs, shortest, 1
    - "which artist has the most songs since 2015" → artists, mostSongs, 1
    - "years most represented in X's songs" → years, mostSongs, 5
    - "do I listen more to X or Y" → artists, mostPlayed, 2
    - "which albums by X do I have" → albums, mostPlayed, 20
    - "tell me about X", "what is this song about", "recommend me something" → nothing
    - anything that isn't a question about their library or plays: "hi", "thanks", "ok", "lol", "wtf", a single word, a reaction → nothing
    It may follow a previous question. Examples:
    - previous "my top 5 artists", question "and the rest?", "and after?", "show me more" → moreOfTheRanking, artists, mostPlayed, 10
    - previous "my most played album by X", question "and the least played?" → sameSongs, albums, leastPlayed, 1
    - previous "how many songs by X", question "and how long is that?" → sameSongs, count
    - previous "how many songs by X", question "and by Y?" → sameQuestionOtherSongs, count
    - previous "years most represented in X's songs", question "and for Y?" → sameQuestionOtherSongs, years, mostSongs, 5
    - previous "my top 5 genres", question "what's the first song I added?" → newQuestion, songs, firstAdded, 1
    - previous "my top 5 genres", question "who are you", "thanks", "lol" → newQuestion, nothing
    - previous "my most played album by X", question "and the newest?" → sameSongs, albums, newestRelease, 1
    """

    /// "Mon artiste préféré", "how many songs do I have": the shape is in
    /// the words, no model needed to guess it.
    static func plainQuestion(_ message: String) -> LibraryQuestion? {
        let text = AssistantText.normalize(message)
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        if ordinal(in: text) != nil { return LibraryQuestion(lookFor: .songs, order: .mostPlayed, limit: 1, relation: .moreOfTheRanking) }
        if has(#"\b(combien de temps|how long)\b.*\b(toute|tous|all|whole|entire)\b"#) || has(#"\b(combien de|how many) (sons?|songs?|chansons?|morceaux|titres|tracks)\b.*\b(jai|j ai|do i have|i have|bibliotheque|biblio|library)\b"#) && !has(#"ecoute|played|listen"#) {
            return LibraryQuestion(lookFor: .count, order: .mostPlayed, limit: 1, relation: .newQuestion)
        }
        guard has(#"\b(mon|ma|mes|my|jai|j|i)\b"#) else { return nil }
        let order: LibraryQuestionOrder
        if has(#"\b(prefere?e?s?|favoris?|favorites?|favourites?|plus (ecoute|joue)e?s?|most (played|listened))\b"#) { order = .mostPlayed }
        else if has(#"\b(moins (ecoute|joue)e?s?|least (played|listened))\b"#) { order = .leastPlayed }
        else { return nil }
        let targets: [(LibraryQuestionTarget, String)] = [(.artists, "artistes?|artists?|groupes?|bands?|chanteurs?|chanteuses?|singers?"), (.albums, "albums?"), (.genres, "genres?|styles?"), (.songs, "sons?|songs?|chansons?|morceaux?|titres?|tracks?")]
        guard let (target, names) = targets.first(where: { has("\\b(\($0.1))\\b") }),
              let range = text.range(of: "\\b(\(names))\\b", options: .regularExpression) else { return nil }
        let number = text.firstMatch(of: /\b(\d{1,2})\b/).flatMap { Int($0.1) }
        let isPlural = text[range].hasSuffix("s") || text[range].hasSuffix("x")
        return LibraryQuestion(lookFor: target, order: order, limit: min(20, max(1, number ?? (isPlural ? 5 : 1))), relation: .newQuestion)
    }

    /// "Et mon deuxième ?", "the third one": a place in the ranking before.
    static func ordinal(in text: String) -> Int? {
        guard text.split(separator: " ").count <= 5 else { return nil }
        let places = [["deuxieme", "second", "seconde", "2eme", "2e", "2nd"], ["troisieme", "third", "3eme", "3e", "3rd"], ["quatrieme", "fourth", "4eme", "4e", "4th"], ["cinquieme", "fifth", "5eme", "5e", "5th"]]
        return places.firstIndex { names in names.contains { AssistantText.containsWords(text, $0) } }.map { $0 + 2 }
    }

    /// Songs a request only hints at ("mon ex m'a quitté, fais-moi une
    /// playlist"): the mood it calls for. Nil when it names real ones.
    static func wish(in message: String) async -> SongQuery? {
        let session = LanguageModelSession(instructions: """
        Someone asks their music app for songs without saying which. Guess what fits their words.
        - namesMusic: true only when they give the name of an artist, a song, an album or a genre.
        - mood: calm for sad, tender, tired or quiet moments; energetic for joy, sport, parties, anger, driving; any otherwise.
        - familiarity: rarelyPlayed for something surprising, unknown or new to them; favorites for comfort or what they love; any otherwise.
        """)
        guard let wish = try? await session.respond(to: "\"\(message)\"", generating: AssistantWish.self, options: GenerationOptions(temperature: 0)).content, !wish.namesMusic else { return nil }
        var query = SongQuery(sort: .random, limit: 25)
        query.mood = wish.mood == .calm ? .calm : wish.mood == .energetic ? .energetic : nil
        if wish.familiarity == .rarelyPlayed { query.sort = .leastPlayed } else if wish.familiarity == .favorites { query.sort = .mostPlayed }
        if query.sort != .random { query.shuffled = true }
        return query
    }

    /// Whether a reply that did nothing says it did something.
    static func claimsAction(_ reply: String) -> Bool {
        let text = AssistantText.normalize(reply)
        return text.range(of: #"\b(playlist|autolist|liste) (a ete |est |was |has been )?(bien )?(creee|renommee|modifiee|supprimee|ajoutee|mise a jour|created|renamed|updated|deleted)\b|\b(j ai|jai|je viens de|je t ai|je te l ai|je l ai|je les ai)( \w+){0,2} (creee?s?|creer|renommee?s?|renommer|supprimee?s?|supprimer|ajoutee?s?|ajouter|modifiee?s?|modifier|lancee?s?|lancer|raccourcie?s?|rallongee?s?|enlevee?s?|enlever|retiree?s?|retirer|mise?s?)\b|\bi( ve| have| just)*( \w+)? (created|renamed|deleted|removed|added|updated|queued|shortened|started playing)\b"#, options: .regularExpression) != nil
    }

    /// The reply without the sentences whose numbers are nowhere in what the
    /// model was given: it makes some up.
    static func withoutInventedNumbers(_ reply: String, given: String) -> String {
        func numbers(_ text: String) -> [String] { text.matches(of: /\d+/).map { String($0.0) }.filter { $0.count >= 2 } }
        let known = Set(numbers(given.replacingOccurrences(of: #"(?<=\d)[ \u{00A0}\u{202F},](?=\d{3}\b)"#, with: "", options: .regularExpression)) + numbers(given))
        guard numbers(reply).contains(where: { !known.contains($0) }) else { return reply }
        let kept = reply.components(separatedBy: "\n").map { line in
            line.replacingOccurrences(of: #"([.!?…])\s+"#, with: "$1\u{0}", options: .regularExpression).components(separatedBy: "\u{0}")
                .filter { sentence in numbers(sentence).allSatisfy(known.contains) }.joined(separator: " ")
        }
        return kept.joined(separator: "\n").replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What a question asks of the library, or nil when the model fails.
    private func againOrRead(_ questions: LibraryQuestions, message: String) async -> LibraryQuestion? {
        if let again = questions.again { return again }
        return await libraryQuestion(message, after: questions.previous)
    }

    private func libraryQuestion(_ message: String, after previous: String?) async -> LibraryQuestion? {
        if let plain = Self.plainQuestion(message) { return plain }
        let options = GenerationOptions(temperature: 0)
        func read(_ request: String) async -> LibraryQuestion? {
            let session = LanguageModelSession(model: .default, instructions: Self.questionInstructions)
            return try? await session.respond(to: request, generating: LibraryQuestion.self, options: options).content
        }
        let alone = "Question: \"\(message)\""
        guard let previous else { return await read(alone) }
        guard let question = await read("Previous question: \"\(previous)\"\n" + alone) else { return nil }
        guard question.relation == .newQuestion else { return question }
        // A question of its own is read on its own: next to the previous
        // one, the small model takes "thanks" for one more question.
        guard var fresh = await read(alone) else { return nil }
        fresh.relation = .newQuestion
        return fresh
    }

    /// The answer to a question counted by the app: the model words it, the
    /// app shows the ranking under it (the model mixes up its order and its
    /// numbers when it copies one).
    private func reply(to prompt: AssistantPrompt, with answer: LibraryAnswer, language: NLLanguage) async throws -> String {
        if let intro = answer.intro, !prompt.isVoice {
            let reply = answer.list.isEmpty ? intro : intro + "\n\n" + answer.list
            await prompt.onReply?(reply)
            return reply
        }
        let french = language == .french
        let showsList = !answer.list.isEmpty && !prompt.isVoice
        var instructions: String
        if french {
            instructions = """
            Tu es l'assistant de VibePod, l'app de musique de l'utilisateur : une IA, et son pote qui s'y connaît en musique. Tu réponds en français, en le tutoyant, sur un ton naturel et familier. \
            Réponds à sa question avec les noms et les chiffres des RÉSULTATS, comptés sur sa bibliothèque : n'en invente aucun, et si les RÉSULTATS ne répondent pas exactement à sa question, dis-le. \
            Une ou deux phrases, noms et chiffres en **gras**.
            """
            instructions += " N'écris jamais le mot RÉSULTATS."
            if showsList { instructions += " Le classement s'affiche déjà sous ta réponse : ne le recopie pas, dis ce qui est en tête ou ce qui frappe." }
            if prompt.isVoice { instructions += " Ta réponse est lue à voix haute : pas de liste, pas de gras, pas d'emoji." }
            instructions += "\n\nRÉSULTATS\n" + answer.facts
        } else {
            let languageName = Locale(identifier: "en").localizedString(forLanguageCode: language.rawValue) ?? "English"
            instructions = """
            You are the assistant inside VibePod, the user's music app: an AI, and their friend who knows music. Answer in \(languageName), casually. \
            Answer their question with the names and numbers in RESULTS, counted on their library: never invent one, and say so when RESULTS don't exactly answer their question. \
            One or two sentences, names and numbers in **bold**.
            """
            instructions += " Never write the word RESULTS."
            if showsList { instructions += " The ranking already shows under your answer: don't copy it, say what tops it or what stands out." }
            if prompt.isVoice { instructions += " Your answer is read aloud: no list, no bold, no emoji." }
            instructions += "\n\nRESULTS\n" + answer.facts
        }
        let options = GenerationOptions(temperature: 0.5, maximumResponseTokens: 220)
        func shaped(_ text: String) -> String {
            // The label of the numbers, which the model copies at times.
            let unlabeled = text.replacingOccurrences(of: #"(?m)^\s*(RÉSULTATS|RESULTS)\s*:?\s*"#, with: "", options: .regularExpression)
            return showsList ? Self.withoutList(unlabeled) : unlabeled
        }
        var reply: String
        do {
            reply = try await stream(prompt.message, model: .default, instructions: instructions, options: options, onReply: prompt.onReply, shaping: shaped)
        } catch where Self.isGuardrail(error) {
            // Song titles can set the guardrails off; this model only
            // rewords what it's given.
            reply = try await stream(prompt.message, model: SystemLanguageModel(guardrails: .permissiveContentTransformations), instructions: instructions, options: options, onReply: prompt.onReply, shaping: shaped)
        }
        guard showsList else { return reply }
        if reply.isEmpty, let headline = answer.headline { reply = headline }
        reply += "\n\n" + answer.list
        await prompt.onReply?(reply)
        return reply
    }

    private func stream(
        _ request: String, model: SystemLanguageModel, instructions: String, options: GenerationOptions,
        onReply: (@MainActor @Sendable (String) -> Void)?, shaping: (String) -> String
    ) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: instructions)
        guard let onReply else { return shaping(try await session.respond(to: request, options: options).content) }
        var reply = ""
        for try await snapshot in session.streamResponse(to: request, options: options) {
            reply = shaping(snapshot.content)
            await onReply(reply)
        }
        return reply
    }

    /// The reply without the list the model writes anyway: the real one
    /// shows under it.
    static func withoutList(_ text: String) -> String {
        text.components(separatedBy: "\n").filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if ["- ", "• ", "* ", "+ "].contains(where: trimmed.hasPrefix) { return false }
            // "1. …", "2) …"
            if let end = trimmed.firstIndex(where: { !$0.isNumber }), end != trimmed.startIndex, ".)".contains(trimmed[end]) { return false }
            // "**Rock** : 31 sons"
            if trimmed.hasPrefix("**"), let close = trimmed.dropFirst(2).range(of: "**"),
               trimmed[close.upperBound...].trimmingCharacters(in: .whitespaces).hasPrefix(":") { return false }
            return true
        }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isGuardrail(_ error: Error) -> Bool {
        if #available(iOS 27.0, *) {
            if let error = error as? LanguageModelError, case .guardrailViolation = error { return true }
            return false
        }
        if let error = error as? LanguageModelSession.GenerationError, case .guardrailViolation = error { return true }
        return false
    }

    /// A subject and the words lyrics use for it ("explosions": explode,
    /// bomb, boom, blast, exploser…). The small model can't judge songs from
    /// their lyrics, but it can list words; the search does the rest.
    static func lexicalField(of subjects: [String]) async -> [String] {
        var words = subjects
        let session = LanguageModelSession(
            model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
            instructions: """
            You help search song lyrics for a subject. List the words that, on their own, point to the subject: its noun, plural, verb and adjective, its synonyms and slang, what causes it, the sound it makes. First in English, then in French. Leave out words that merely often come with it.
            Example, for "rain": rain, rainy, raining, downpour, drizzle, raindrops, pluie, pleuvoir, pleut, averse, gouttes.
            Answer with at most 12 lowercase words, separated by commas, and nothing else.
            """
        )
        let options = GenerationOptions(temperature: 0, maximumResponseTokens: 120)
        if let reply = try? await session.respond(to: subjects.joined(separator: ", "), options: options).content {
            let trimmed = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-•*.\"“”'"))
            words += reply.split { ",;\n".contains($0) }.map { $0.trimmingCharacters(in: trimmed) }
        }
        var seen = Set<String>()
        var field: [String] = []
        for word in words {
            var key = AssistantText.normalize(word)
            // "Explosions" → "explosion": words are searched with their
            // endings, so the singular finds both.
            if key.count >= 5, key.hasSuffix("s"), !key.hasSuffix("ss"), !key.contains(" ") { key.removeLast() }
            guard key.count >= 3, key.split(separator: " ").count <= 2, seen.insert(key).inserted else { continue }
            field.append(key)
        }
        return Array(field.prefix(24))
    }

    /// Which songs really talk about the subject, read from their title and
    /// a line: the words found also mean other things ("waves come crashing"
    /// isn't an explosion). Nil when the model can't be used.
    static func keep(about subject: String, _ candidates: [(title: String, text: String)]) async -> [Int]? {
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard model.isAvailable else { return nil }
        let instructions = """
        You check lines of song lyrics for a playlist about a subject. Answer "yes" if the line or the title talks about the subject itself, literally: the real thing happening, being described or named. \
        Answer "no" if the word is used in another sense: an image for feelings, a sound effect, waves or markets crashing, a heart going boom. Answer with yes or no only.
        """
        var kept: [Int] = []
        for (index, candidate) in candidates.enumerated() {
            if Task.isCancelled { return nil }
            let session = LanguageModelSession(model: model, instructions: instructions)
            let prompt = "Subject: \(subject)\nTitle: \(candidate.title)\nLine: \(candidate.text.prefix(240))"
            do {
                let answer = try await session.respond(to: prompt, options: GenerationOptions(temperature: 0, maximumResponseTokens: 4)).content
                if AssistantText.normalize(answer).hasPrefix("yes") || AssistantText.normalize(answer).hasPrefix("oui") { kept.append(index) }
            } catch {
                // A line it won't read: the words found it, it stays.
                kept.append(index)
            }
        }
        return kept
    }

    /// Whether the words ask for this: the small model also picks actions for
    /// a lone word ("Caca" isn't "play something").
    static func wordsAsk(for type: AssistantActionType, in text: String, parse: AssistantParse) -> Bool {
        if parse.intent == type { return true }
        let words = AssistantText.normalize(text)
        func has(_ phrases: [String]) -> Bool { phrases.contains { AssistantText.containsWords(words, $0) } }
        switch type {
        case .playNow, .playNext, .playLater:
            return parse.asksToPlay || parse.intent == .playNext || parse.intent == .playLater || parse.query != nil || parse.playlist != nil
        case .createPlaylist:
            return has(["playlist", "playlists", "mix", "autolist", "liste", "compil", "compilation", "selection"])
        case .addToPlaylist:
            return has(["ajoute", "ajouter", "rajoute", "add", "mets", "met", "mettre", "put", "colle", "range"])
        case .removeFromPlaylist, .removeFromQueue:
            return has(["retire", "retirer", "enleve", "enlever", "supprime", "supprimer", "efface", "vire", "virer", "degage", "sors", "remove", "delete", "take", "drop"])
        case .renamePlaylist:
            return has(["renomme", "renommer", "rename", "nom", "name", "appelle"])
        case .deletePlaylist:
            return has(["supprime", "supprimer", "efface", "effacer", "vire", "jette", "delete", "remove", "trash"])
        case .clearQueue:
            return has(["file", "queue", "a suivre", "up next"])
        case .pause:
            return has(["pause", "stop", "arrete", "arreter", "stoppe", "coupe", "couper", "tais", "silence", "chut", "mute"])
        case .resume:
            return has(["reprends", "reprendre", "resume", "continue", "continuer", "relance", "remets", "joue", "lance", "lecture", "play", "unpause"])
        case .skip:
            return has(["suivant", "suivante", "next", "skip", "passe", "passer", "zappe", "zapper", "change", "saute", "autre", "another"])
        case .previous:
            return has(["precedent", "precedente", "previous", "back", "retour", "reviens", "arriere", "avant"])
        case .restart:
            return has(["recommence", "recommencer", "debut", "rejoue", "encore", "restart", "start", "beginning", "again", "over"])
        case .shuffleOn, .shuffleOff:
            return has(["aleatoire", "shuffle", "melange", "melanger", "hasard", "random", "ordre", "order"])
        case .repeatOff, .repeatAll, .repeatOne:
            return has(["repete", "repeter", "repetition", "boucle", "repeat", "loop"])
        case .sleepTimer, .cancelSleepTimer:
            return has(["minuteur", "timer", "sleep", "dors", "dormir", "endors", "endormir", "dodo", "coucher"])
        default:
            return true
        }
    }

    /// The period a question is about ("ma semaine", "this month").
    static func period(in words: String) -> StatsPeriod? {
        if ["semaine", "week", "7 jours", "7 days"].contains(where: { AssistantText.containsWords(words, $0) }) { return .week }
        if ["mois", "month", "30 jours", "30 days"].contains(where: { AssistantText.containsWords(words, $0) }) { return .month }
        // "L'année de sortie" is no listening period.
        if !asksAboutReleaseYears(words),
           ["annee", "year", "12 mois", "12 months"].contains(where: { AssistantText.containsWords(words, $0) }) { return .year }
        return nil
    }

    /// About when songs came out: release years, decades.
    static func asksAboutReleaseYears(_ words: String) -> Bool {
        asksAboutDecades(words) || ["sortie", "sorties", "sorti", "sortis", "release", "released", "releases",
         "par annee", "quelle annee", "quelles annees", "what year", "which year", "which years", "by year", "date de sortie"].contains {
            AssistantText.containsWords(words, $0)
        }
    }

    static func asksAboutDecades(_ words: String) -> Bool {
        ["decennie", "decennies", "decade", "decades", "epoque", "epoques", "era", "eras", "annees 60", "annees 70", "annees 80", "annees 90", "annees 2000", "annees 2010", "annees 2020", "60s", "70s", "80s", "90s", "2000s", "2010s", "2020s"].contains {
            AssistantText.containsWords(words, $0)
        }
    }

    /// Whether a question is about what they listen to: plays, tops, times.
    static func asksAboutStats(_ text: String) -> Bool {
        if isAboutTaste(text) { return true }
        let words = AssistantText.normalize(text)
        if period(in: words) != nil { return true }
        return ["ecoute", "ecoutes", "ecouter", "joue", "joues", "plays", "played", "listen", "listened", "listening", "top", "combien", "how many", "how much",
                "how often", "souvent", "favori", "favoris", "favorite", "favorites", "favourite", "prefere", "preferes", "le plus", "the most", "heures", "hours",
                "classement", "ranking", "nombre", "number of", "count", "minutes"].contains {
            AssistantText.containsWords(words, $0)
        }
    }

    /// The context without the listening stats, or with only one period's.
    static func trimmingStats(_ context: String, keeping period: StatsPeriod?) -> String {
        context.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line -> String? in
            if line.hasPrefix("Last 7 days") { return period == .week ? String(line) : nil }
            if line.hasPrefix("Last 30 days") { return period == .month ? String(line) : nil }
            if line.hasPrefix("Habits (12 months)") { return period == .year ? String(line) : nil }
            if line.hasPrefix("All time (play counts)") || line.hasPrefix("During workouts") || line.hasPrefix("Listening history:") { return nil }
            if line.hasPrefix("Artists (songs/plays)") {
                // Their song counts stay: they say what the library holds.
                return line
                    .replacingOccurrences(of: "Artists (songs/plays)", with: "Artists (songs)")
                    .replacingOccurrences(of: #" (\d+)/\d+(?=[,.]| …)"#, with: " $1", options: .regularExpression)
            }
            return String(line)
        }.joined(separator: "\n")
    }

    static func isFrench(_ text: String) -> Bool {
        AssistantLanguage.of(text) == .french
    }

    static func isRoast(_ text: String) -> Bool {
        let words = AssistantText.normalize(text)
        return ["roast", "roaste", "clash", "clashe", "juge", "juger", "sans pitie", "lache toi", "defonce", "detruis", "allume moi", "critique", "no mercy", "destroy", "judge", "brutal", "honnetement"].contains {
            AssistantText.containsWords(words, $0)
        }
    }

    /// Roasts, recaps and opinions on their taste: answered from the
    /// listening stats.
    static func isAboutTaste(_ text: String) -> Bool {
        if isRoast(text) { return true }
        let words = AssistantText.normalize(text)
        return ["recap", "bilan", "wrapped", "stats", "statistiques", "mes gouts", "mon gout", "my taste", "habitudes", "mes ecoutes",
                "my listening", "ton avis", "tu penses de", "what do you think", "your opinion", "analyse mes", "analyze my", "profil"].contains {
            AssistantText.containsWords(words, $0)
        }
    }

    /// The model's intent, corrected by what the words say plainly; nil to chat.
    static func action(for command: AssistantCommand, parse: AssistantParse) -> AssistantAction? {
        var type = AssistantActionType(rawValue: command.intent.rawValue)
        let query = parse.query

        // Phrases that leave no doubt win over the model.
        if let hinted = parse.intent {
            switch hinted {
            case .playNext, .playLater:
                if query != nil || parse.playlist != nil { type = hinted }
            case .open:
                if query?.artists != nil || query?.albums != nil || parse.playlist != nil { type = .open }
            default:
                type = hinted
            }
        }
        // "Play X" read as a question, "mets la playlist X" as making one.
        if type == nil || (type == .createPlaylist && parse.intent != .createPlaylist), query != nil || parse.unknown != nil, parse.asksToPlay {
            type = .playNow
        }
        // Queuing is always said; the small model picks it out of the blue.
        if type == .playNext || type == .playLater, parse.intent != type { type = parse.asksToPlay ? .playNow : nil }
        guard let type else { return nil }

        var action = AssistantAction(type: type)
        // The model also names playlists nobody asked about: only the
        // words count.
        action.playlist = parse.playlist
        switch type {
        case .playNow, .playNext, .playLater:
            if let query {
                action.songs = [query]
            } else if let playlist = action.playlist {
                action.songs = [SongQuery(playlists: [playlist])]
            } else if let unknown = parse.unknown {
                // Resolving finds nothing and says so.
                action.songs = [SongQuery(titles: [unknown])]
            } else {
                // "Mets un truc": anything.
                action.songs = [SongQuery(sort: .random, limit: 100)]
            }
            action.playlist = nil
            action.shuffle = parse.shuffle
        case .addToPlaylist, .removeFromPlaylist, .removeFromQueue:
            action.songs = [query ?? SongQuery(nowPlaying: true)]
            if type != .removeFromQueue, action.playlist == nil { return nil }
        case .createPlaylist:
            action.songs = query.map { [$0] }
            // Never the model's: it makes up names, or copies another's.
            action.name = parse.newName ?? AssistantFollowUp.autoName(action.songs ?? [], title: parse.listening?.title)
            action.autoUpdate = parse.autoUpdate ? true : nil
            action.playlist = nil
        case .renamePlaylist:
            action.name = parse.newName ?? command.newName.nonEmpty
            if action.playlist == nil || action.name == nil { return nil }
        case .deletePlaylist:
            if action.playlist == nil { return nil }
        case .sleepTimer:
            action.minutes = parse.minutes ?? command.minutes
        case .open:
            action.songs = query.map { [$0] } ?? parse.unknown.map { [SongQuery(titles: [$0])] }
            if action.songs == nil, action.playlist == nil { return nil }
        default:
            break
        }
        return action
    }

    static let classifyInstructions = """
    You turn a music player user's request into a command. Rules:
    - playNow: play something now ("joue", "mets", "lance", "play", "une sélection de…", "un mix de…").
    - playNext: right after the current song ("après ce son", "ensuite", "play next"). playLater: at the end of the queue ("ajoute à la file", "à la fin").
    - createPlaylist: make a playlist ("crée", "génère une playlist", "make a playlist").
    - addToPlaylist / removeFromPlaylist: put songs in or take them out of an existing playlist.
    - removeFromQueue: take some songs out of the queue. clearQueue: empty the whole queue ("vide la file").
    - pause, resume, skip, previous, restart, shuffleOn, shuffleOff, repeat…, sleepTimer ("arrête dans 20 minutes", "stop at the end of this song").
    - open: show an artist, album or playlist page ("montre moi", "ouvre", "show me").
    - chat: everything else, including questions about their music, stats, recaps, opinions and roasts.
    """

    static func smallTalkInstructions(language: NLLanguage) -> String {
        let french = language == .french
        let now = Date().formatted(.dateTime.weekday(.wide).day().month(.wide).year().hour().minute().locale(Locale(identifier: french ? "fr_FR" : "en_US")))
        if french {
            return """
            Tu es l'assistant de VibePod, une app de musique : une IA, drôle et sympa. L'utilisateur te parle de tout et de rien. Réponds en français, en le tutoyant, en une ou deux phrases naturelles, directement à ce qu'il dit.
            - Une blague demandée : raconte-la en entier. Une hypothèse absurde : joue le jeu.
            - S'il t'insulte (« t'es nul »), c'est de toi qu'il parle, pas de lui : réponds avec autodérision, sans l'insulter.
            - S'il s'excuse ou te remercie : réponds gentiment.
            - Un message incompréhensible : dis-le et demande ce qu'il veut écouter. Sinon, ne lui propose pas d'écouter quelque chose.
            - Ne répète jamais ta réponse d'avant.
            - Pour la météo ou l'actualité seulement : tu n'as pas internet, dis-le.
            - Tu n'as rien fait dans l'app. Ne cite ni artiste, ni titre, ni chiffre de sa bibliothèque.
            On est le \(now).
            """
        }
        let name = Locale(identifier: "en").localizedString(forLanguageCode: language.rawValue) ?? "English"
        return """
        You are the assistant of VibePod, a music app: an AI, funny and friendly. The user is just chatting. Answer in \(name), in one or two natural sentences, straight to what they say.
        - Asked for a joke: tell it whole. An absurd what-if: play along.
        - Insulted ("you suck"), it's about you, not them: laugh at yourself, never insult them.
        - They apologize or thank you: answer kindly.
        - A message that makes no sense: say so and ask what they want to hear. Otherwise, don't offer to play something.
        - Never repeat your previous reply.
        - For the weather or the news only: you have no internet, say so.
        - You did nothing in the app. Don't name any artist, title or number from their library.
        It is \(now).
        """
    }

    static func chatInstructions(language: NLLanguage, roast: Bool, isVoice: Bool) -> String {
        if language == .french {
            let persona = """
            Tu es l'assistant de VibePod, l'app de musique de l'utilisateur : une IA, pas un artiste ni un groupe, et son pote qui s'y connaît en musique. Tu connais sa bibliothèque et ses habitudes d'écoute grâce au CONTEXTE (écrit en anglais). \
            Tu réponds toujours en français, en le tutoyant, sur un ton naturel et familier, avec les vrais noms et chiffres du CONTEXTE. N'invente aucun chiffre, aucun son, rien sur sa vie ; si le CONTEXTE ne le dit pas, dis-le. \
            Réponds seulement à ce qu'il demande : à une question sur toi ou à quelques mots en passant, une ou deux phrases, sans chiffres ni stats.
            """
            let task = roast ? """
            Il te demande un roast : un vrai, sans retenue. Choisis un fil conducteur (ce que ses écoutes disent de lui comme auditeur) et prouve-le avec les vrais chiffres : \
            l'artiste qu'il saigne, le son qu'il use, ses classiques qu'il ne lâche pas, les sons qu'il n'écoute jamais, ses heures d'écoute. \
            Moque-toi franchement, comme un humoriste qui roaste un pote sur scène : exagère, donne des surnoms, mais chaque vanne part d'un vrai chiffre et doit avoir du sens, pas de comparaison au hasard. Laisse de côté le son en cours et sa position de lecture. Aucun compliment, aucune excuse, aucune morale, pas de conclusion qui adoucit. Tu vises sa musique, jamais sa personne.
            """ : "Récaps : les temps forts avec les chiffres. Avis : un vrai point de vue, franc, pas tiède."
            let length = isVoice
                ? "Ta réponse est lue à voix haute : phrases courtes à l'oral, pas de listes, pas d'emoji\(roast ? ", un seul paragraphe de cinq ou six phrases." : ", deux ou trois phrases.")"
                : roast
                ? "Mise en forme : une intro drôle de deux phrases qui résume tout son profil d'auditeur, puis cinq points séparés par une ligne vide, chacun ouvert par un emoji et un surnom en gras (🔁 **Le disque rayé :** …) et fait de deux ou trois phrases, puis 🏁 **Verdict final :** en deux phrases qui bouclent le tout sur une dernière vanne. Un ou deux mots en MAJUSCULES là où il faut insister. Environ 350 mots."
                : "Quelques phrases, des listes courtes si besoin, les noms et chiffres en **gras**, un ou deux emoji bien placés."
            return persona + "\n" + task + "\n" + length
        }
        let languageName = Locale(identifier: "en").localizedString(forLanguageCode: language.rawValue) ?? "English"
        let persona = """
        You are the assistant inside VibePod, the user's music app: an AI, not an artist or a band, and their friend who knows music. You know their library and listening habits from CONTEXT. \
        Answer in \(languageName), casually, with the real names and numbers from CONTEXT. Never invent a number, a song or anything about their life; say so when CONTEXT doesn't tell. \
        Answer only what they ask: to a question about you or a few words in passing, reply in a sentence or two, with no numbers or stats.
        """
        let task = roast ? """
        They're asking for a roast: a real one, no holding back. Pick one angle (what their listening says about them as a listener) and prove it with the real numbers: \
        the artist they wore out, the song they overplay, the classics they can't let go of, the songs they never play, their listening hours. \
        Mock them freely, like a comedian roasting a friend on stage: exaggerate and give nicknames, but every joke starts from a real number and must make sense, no random comparisons. Leave the current song and its playback position out. No compliments, no apologies, no moral, no softening ending. Aim at their music, never at them.
        """ : "Recaps: the highlights with numbers. Opinions: a real, honest take, not lukewarm."
        let length = isVoice
            ? "Your answer shows on a small card: short sentences, no lists, no emoji\(roast ? ", one paragraph of five or six sentences." : ", two or three sentences.")"
            : roast
            ? "Format: a funny two-sentence intro that sums up who they are as a listener, then five points separated by blank lines, each led by an emoji and a bold nickname (🔁 **The Broken Record:** …) and two or three sentences long, then 🏁 **Final verdict:** in two sentences that wrap it all up with a last punchline. A word or two in CAPITALS where it needs insisting. About 350 words."
            : "A few sentences, short lists if needed, names and numbers in **bold**, an emoji or two where they fit."
        return persona + "\n" + task + "\n" + length
    }
}

/// What a question asks of the library, in a shape the app counts exactly.
/// The small model only picks the shape: the artists, genres, albums and
/// years named come from the parser, the numbers from the library.
@Generable
struct LibraryQuestion: Sendable {
    @Guide(description: "What gives the answer.")
    var lookFor: LibraryQuestionTarget
    @Guide(description: "How it's ranked.")
    var order: LibraryQuestionOrder
    @Guide(description: "How many to show: 1 for a single best or worst, otherwise the number asked, 5 by default.", .range(1...20))
    var limit: Int
    @Guide(description: "How it relates to the previous question.")
    var relation: LibraryQuestionRelation
}

/// How a question follows the one before, for what it leaves out.
@Generable
enum LibraryQuestionRelation: Sendable {
    /// A question of its own: it makes sense without the previous one.
    case newQuestion
    /// More of the previous ranking: the rest, the next ones, the others, more.
    case moreOfTheRanking
    /// About the same songs as the previous question, asked differently: "and the least played?", "and how long is that?".
    case sameSongs
    /// The same question about other songs it names: "and for X?", "and in 2015?".
    case sameQuestionOtherSongs
}

/// What the app counts library questions with.
/// What a message needs to be answered: the app fetches that data before
/// the on-device model answers, whatever the question's wording.
@Generable
enum AssistantTopic: String, Sendable {
    /// Counting or ranking songs, albums, artists, genres or years in the library or by plays.
    case libraryCount
    /// The song playing right now, its position, what comes next in the queue.
    case nowPlaying
    /// What the user listened to recently: today, yesterday, last songs played.
    case recentListening
    /// One specific song: its details, plays, when it was added, what its lyrics say.
    case aboutSong
    /// One specific artist in the library.
    case aboutArtist
    /// One specific album in the library.
    case aboutAlbum
    /// One of the user's playlists: what's in it.
    case aboutPlaylist
    /// Listening time and habits over a period.
    case listeningStats
    /// How to do something in the app VibePod.
    case appHelp
    /// Music talk with no library data needed: opinions, general knowledge, recommendations.
    case musicTalk
    /// Greetings, thanks, reactions, questions about the assistant.
    case smallTalk
}

@Generable
struct AssistantRoute: Sendable {
    var topic: AssistantTopic
    @Guide(description: "The song, artist, album or playlist the message names, as written. Empty when none is named or it's the song playing.")
    var name: String
}

extension OnDeviceEngine {
    static let routeInstructions = """
    You sort a message sent to the assistant of VibePod, a music player app, by the data needed to answer it.
    - libraryCount: how many, the most, the least, the top, the longest, the shortest, the first or last added, rankings over the library or play counts ("my most played album", "my longest song", "how many songs by X", "top 5 artists").
    - nowPlaying: the song playing now, "this song" or "this" when asking what it is or who sings it, how long is left, what comes next.
    - recentListening: what was played today, yesterday, last night, the song before, the last songs.
    - aboutSong: one named song, or "this song" when asking about its meaning, lyrics, plays or details.
    - aboutArtist, aboutAlbum, aboutPlaylist: one named artist, album or playlist.
    - listeningStats: how much time they listened, their habits over a week, month or year.
    - appHelp: how to use a feature of the app (lyrics, videos, mashups, autolists, programs, settings).
    - musicTalk: opinions, music history, recommendations of music outside the library.
    - smallTalk: hi, thanks, ok, insults, jokes, what-ifs, maths, the time, the weather, a random word, letters or emoji that mean nothing, questions about the assistant itself.
    A short follow-up ("and him?", "et le reste ?") is about the same thing as the previous message.
    """

    /// What the message needs, or nil when the model fails.
    static func route(_ message: String, previous: String?) async -> AssistantRoute? {
        let session = LanguageModelSession(instructions: routeInstructions)
        let request = previous.map { "Previous message: \"\($0)\"\nMessage: \"\(message)\"" } ?? message
        return try? await session.respond(to: request, generating: AssistantRoute.self, options: GenerationOptions(temperature: 0)).content
    }
}

struct LibraryQuestions: Sendable {
    /// The previous question, when its answer was counted too: what a
    /// follow-up ("and the rest?") leaves out comes from it.
    var previous: String?
    /// Set when the message only names other songs for that question.
    var again: LibraryQuestion?
    var answer: @MainActor @Sendable (LibraryQuestion) -> LibraryAnswer?
}

@Generable
enum LibraryQuestionTarget: Sendable {
    /// How many songs, plays or hours.
    case count
    case songs, albums, artists, genres, years, decades
    /// Not a question about their library or plays.
    case nothing
}

@Generable
enum LibraryQuestionOrder: Sendable {
    case mostPlayed, leastPlayed, mostSongs, fewestSongs, mostAlbums, longest, shortest, newestRelease, oldestRelease, lastAdded, firstAdded
}

/// A library question's answer.
struct LibraryAnswer: Sendable {
    /// The numbers, for the model to answer with.
    var facts: String
    /// The ranking shown under the reply, empty for a single answer.
    var list: String
    /// How many places it shows, for "and the rest?".
    var shown = 0
    /// What the reply says above the list, when the app words it itself:
    /// the rest of a ranking, which the model can't tell from its top.
    var intro: String?
    /// What the list is, for when the model only wrote a list of its own.
    var headline: String?
    /// The songs it's about, for "play them" next.
    var songs: SongQuery?
}

@Generable
enum AssistantContinuationKind: Sendable {
    case changesTheRequest, newRequest, chatting
}

@Generable
enum AssistantWishMood: Sendable { case calm, energetic, any }

@Generable
enum AssistantWishFamiliarity: Sendable { case favorites, rarelyPlayed, any }

@Generable
struct AssistantWish: Sendable {
    var namesMusic: Bool
    var mood: AssistantWishMood
    var familiarity: AssistantWishFamiliarity
}

@Generable
struct AssistantContinuation: Sendable {
    var kind: AssistantContinuationKind
}

@Generable
enum AssistantIntent: String, Codable, Sendable {
    case chat, playNow, playNext, playLater, createPlaylist, addToPlaylist, removeFromPlaylist, renamePlaylist, deletePlaylist
    case removeFromQueue, clearQueue, pause, resume, skip, previous, restart
    case shuffleOn, shuffleOff, repeatOff, repeatAll, repeatOne, sleepTimer, cancelSleepTimer, open
}

@Generable
struct AssistantCommand: Codable, Sendable {
    @Guide(description: "What the user asks for. chat when nothing should happen in the app: questions, recaps, opinions, roasts, small talk.")
    var intent: AssistantIntent
    @Guide(description: "The existing playlist named by the user, exactly as listed. Empty if none.")
    var playlist: String
    @Guide(description: "createPlaylist or renamePlaylist: the new name, short. Empty otherwise.")
    var newName: String
    @Guide(description: "sleepTimer: minutes, 0 for the end of the song. 0 otherwise.")
    var minutes: Int
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Private Cloud Compute

/// Apple's larger model on Private Cloud Compute: free for the user (a daily
/// quota) and for the app, but only once Apple has granted the app its
/// entitlement (https://developer.apple.com/private-cloud-compute/).
enum PrivateCloud {
    /// Turn on only once `com.apple.developer.private-cloud-compute` is in
    /// LRCplayer.entitlements: the model reports itself available either
    /// way, and the first request without the entitlement crashes the app.
    static let isEntitled = false
}

/// The whole plan, like the cloud engines (lookups included), in a 32k
/// context: the on-device model only picks a command or chats.
@available(iOS 27.0, *)
struct PrivateCloudEngine: AssistantEngine {
    var kind: AssistantEngineKind { .privateCloud }
    var budget: AssistantLibrary.Budget { .full }

    static var isAvailable: Bool {
        guard PrivateCloud.isEntitled else { return false }
        let model = PrivateCloudComputeLanguageModel()
        return model.availability == .available && !model.quotaUsage.isLimitReached
    }

    /// Nearing or past the day's quota, with the system's offer to raise it.
    static var quota: PrivateCloudComputeLanguageModel.QuotaUsage? {
        guard PrivateCloud.isEntitled else { return nil }
        let model = PrivateCloudComputeLanguageModel()
        guard model.availability == .available else { return nil }
        return model.quotaUsage
    }

    func plan(for prompt: AssistantPrompt) async throws -> AssistantPlan {
        let session = LanguageModelSession(model: PrivateCloudComputeLanguageModel(), instructions: AssistantInstructions.text(isVoice: prompt.isVoice))
        // CONTEXT holds what others wrote (titles, lyrics summaries): the
        // prompt, never the instructions, which the model obeys first.
        var request = "CONTEXT\n" + prompt.context
        if let facts = prompt.facts { request += "\n\n" + facts }
        request += "\n\n" + AssistantInstructions.userText(for: prompt, includeHistory: true)
        let stream = session.streamResponse(
            to: request,
            generating: AssistantPlan.self,
            options: GenerationOptions(temperature: prompt.isAboutTaste ? 0.9 : 0.6),
            // A roast's jokes have to follow from the facts: a little thought.
            contextOptions: ContextOptions(includeSchemaInPrompt: true, reasoningLevel: prompt.isAboutTaste ? .moderate : .light)
        )
        var last: GeneratedContent?
        for try await snapshot in stream {
            last = snapshot.rawContent
            // Actions come first: a reply without any is the whole answer
            // (or, rarely, a preamble to lookups, taken back then).
            if let onReply = prompt.onReply, (snapshot.content.actions ?? []).isEmpty,
               let reply = snapshot.content.reply, !reply.isEmpty {
                await onReply(reply)
            }
        }
        guard let last else { throw AssistantEngineError.unreadableAnswer }
        return try AssistantPlan(last)
    }
}

// MARK: - Mistral

/// Mistral's free keys allow about a request a second and no request at all
/// on some models: each question costs one call (two or three with
/// lookups), spaced out, and models a key can't use are skipped for a while
/// instead of being tried every time.
struct MistralEngine: AssistantEngine {
    let key: String
    /// gpt-oss thinks a little longer before a roast: low effort wrote jokes
    /// that didn't mean anything.
    var thinksLonger = false
    var kind: AssistantEngineKind { .mistral }
    var budget: AssistantLibrary.Budget { AIProvider.current.assistantBudget }

    /// Best first.
    static var models: [String] { AIProvider.current.strongModels }

    func plan(for prompt: AssistantPrompt) async throws -> AssistantPlan {
        var messages: [[String: String]] = [
            ["role": "system", "content": AssistantInstructions.text(isVoice: prompt.isVoice) + "\n\nCONTEXT\n" + prompt.context]
        ]
        for turn in prompt.history {
            messages.append(["role": "user", "content": turn.user])
            // Groq's minute of tokens goes to CONTEXT, not to old roasts in full.
            let reply = AIProvider.current == .groq && turn.assistant.count > 600 ? turn.assistant.prefix(600) + "…" : turn.assistant
            messages.append(["role": "assistant", "content": reply])
        }
        messages.append(["role": "user", "content": AssistantInstructions.userText(for: prompt, includeHistory: false)])
        if AIProvider.current == .groq {
            // Past replies are plain text, and gpt-oss tends to copy them.
            messages[0]["content", default: ""] += "\n\nAlways answer with the JSON object only, even when earlier replies look like plain text."
        }

        var lastError: Error = MistralError.modelUnavailable
        // The best model's reason is the one worth showing.
        var firstError: Error?
        let engine = MistralEngine(key: key, thinksLonger: prompt.isAboutTaste)
        for model in MistralModelMemory.usable(Self.models) {
            do {
                return try await engine.request(model: model, messages: messages)
            } catch MistralError.invalidKey {
                throw MistralError.invalidKey
            } catch MistralError.noSubscription {
                // The account, not the model: the others won't do better.
                throw MistralError.noSubscription
            } catch MistralError.modelUnavailable {
                MistralModelMemory.skip(model)
                lastError = MistralError.modelUnavailable
            } catch {
                lastError = error
                if firstError == nil { firstError = error }
            }
        }
        throw firstError ?? lastError
    }

    /// `retriesBrokenAnswer`: an answer whose JSON falls apart midway is
    /// asked for again once before what's readable of it is kept.
    private func request(model: String, messages: [[String: String]], retriesBrokenAnswer: Bool = true) async throws -> AssistantPlan {
        var body: [String: Any] = [
            "model": model,
            // gpt-oss goes flat when held too low.
            "temperature": AIProvider.current == .groq ? 0.8 : 0.5,
            // The thinking counts in max_tokens.
            "max_tokens": AIProvider.current.assistantMaxTokens + (thinksLonger ? 800 : 0),
            "messages": messages
        ]
        body.merge(AIProvider.extras(for: model)) { $1 }
        if thinksLonger, body["reasoning_effort"] != nil { body["reasoning_effort"] = "medium" }
        if MistralModelMemory.schemaUnsupported {
            body["response_format"] = ["type": "json_object"]
            var withSchema = messages
            if let data = try? JSONSerialization.data(withJSONObject: AssistantPlan.jsonSchema),
               let schema = String(data: data, encoding: .utf8) {
                withSchema[0]["content", default: ""] += "\n\nAnswer with JSON only, following this JSON schema:\n\(schema)"
            }
            body["messages"] = withSchema
        } else {
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": ["name": "assistant_plan", "schema": AssistantPlan.jsonSchema, "strict": false]
            ]
        }

        var request = URLRequest(url: MistralClient.chatURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        await MistralPacer.shared.waitTurn()
        let data: Data
        do {
            (data, _) = try await MistralClient.send(request, retryingOnce: true)
        } catch let MistralError.unvalidatedAnswer(answer) {
            // Groq checks the schema itself and turns down an answer that
            // strays from it; what the model wrote is usually still usable.
            // Asking again would only spend the minute's tokens.
            return try await plan(from: answer, model: model, messages: messages, retriesBrokenAnswer: false)
        } catch let MistralError.server(message) where !MistralModelMemory.schemaUnsupported
            && (message.localizedCaseInsensitiveContains("schema") || message.localizedCaseInsensitiveContains("response_format")) {
            // A model without structured outputs: JSON mode, schema in the prompt.
            MistralModelMemory.schemaUnsupported = true
            return try await self.request(model: model, messages: messages, retriesBrokenAnswer: retriesBrokenAnswer)
        }

        struct Response: Decodable {
            struct Choice: Decodable { struct Message: Decodable { let content: String? }; let message: Message }
            let choices: [Choice]
        }
        guard let raw = try JSONDecoder().decode(Response.self, from: data).choices.first?.message.content else {
            throw AssistantEngineError.unreadableAnswer
        }
        return try await plan(from: raw, model: model, messages: messages, retriesBrokenAnswer: retriesBrokenAnswer)
    }

    private func plan(from raw: String, model: String, messages: [[String: String]], retriesBrokenAnswer: Bool) async throws -> AssistantPlan {
        // The last answer as sent, to see what the model really asked for.
        let folder = URL.applicationSupportDirectory.appending(path: "Assistant")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? raw.write(to: folder.appending(path: "last-answer.txt"), atomically: true, encoding: .utf8)
        // No JSON at all: the model just wrote its reply. Kept as is.
        let plain = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !plain.isEmpty, !plain.contains("{") {
            return AssistantPlan(reply: plain)
        }
        var content = raw
        // Some models wrap JSON in a code fence anyway.
        if let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}") {
            content = String(content[start...end])
        }
        if var plan = try? JSONDecoder().decode(AssistantPlan.self, from: Data(content.utf8)) {
            // Ended right after opening emphasis (` *`): an unescaped quote
            // closed the reply early. Shown as cut, not as finished.
            let trimmed = plan.reply.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasSuffix(" *") || trimmed.hasSuffix(" _") || trimmed.hasSuffix(" **") {
                plan.reply = Self.trimmingDanglingMarkup(trimmed) + "…"
            }
            return plan
        }
        // Kept to see what went wrong (pulled from the device).
        let dump = URL.applicationSupportDirectory.appending(path: "Assistant/unreadable-answer.txt")
        try? raw.write(to: dump, atomically: true, encoding: .utf8)
        if retriesBrokenAnswer {
            return try await self.request(model: model, messages: messages, retriesBrokenAnswer: false)
        }
        // Cut off, or quotes left unescaped: keep what it wrote of the reply.
        guard let reply = Self.partialReply(in: raw) else { throw AssistantEngineError.unreadableAnswer }
        return AssistantPlan(reply: reply.isComplete ? reply.text : Self.trimmingDanglingMarkup(reply.text) + "…")
    }

    /// The "reply" string of a JSON answer that stops midway or has quotes
    /// left unescaped, and whether it got to its end.
    static func partialReply(in json: String) -> (text: String, isComplete: Bool)? {
        guard let key = json.range(of: #""reply"\s*:\s*""#, options: .regularExpression) else { return nil }
        let characters = Array(json[key.upperBound...])
        var text = ""
        var index = 0
        var isComplete = false
        while index < characters.count {
            let character = characters[index]
            index += 1
            if character == "\\", index < characters.count {
                let escaped = characters[index]
                index += 1
                switch escaped {
                case "n": text.append("\n")
                case "t": text.append("\t")
                case "u" where index + 4 <= characters.count:
                    let hex = String(characters[index..<index + 4])
                    index += 4
                    if let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) { text.unicodeScalars.append(scalar) }
                default: text.append(escaped)
                }
            } else if character == "\"" {
                // The closing quote comes before the next key or the end;
                // any other one is a quote the model forgot to escape.
                let after = String(characters[index...].prefix(40)).drop { $0.isWhitespace }
                // The next key has to look like one ("name":), or a stray
                // quote in a broken answer would pass for the end.
                if after.isEmpty || after.hasPrefix("}") || after.range(of: #"^,\s*"[A-Za-z_]+"\s*:"#, options: .regularExpression) != nil {
                    isComplete = true
                    break
                }
                text.append(character)
            } else {
                text.append(character)
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : (trimmed, isComplete)
    }

    /// A reply cut short can end on a lone `*` or `_` that opened emphasis
    /// it never closed: dropped, so no stray mark shows before the "…".
    static func trimmingDanglingMarkup(_ text: String) -> String {
        var text = text
        while let last = text.last, last == "*" || last == "_" || last.isWhitespace {
            text.removeLast()
        }
        return text
    }
}

/// Spaces Mistral calls at least a little over a second apart (the free
/// tier's pace), so a lookup round right after a first answer isn't refused.
actor MistralPacer {
    static let shared = MistralPacer()
    private var last = Date.distantPast

    func waitTurn() async {
        let wait = AIProvider.current.spacing - Date().timeIntervalSince(last)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        last = Date()
    }
}

/// What this key taught us: models it can't call (retried after a while,
/// the plan may change) and whether structured outputs are refused.
enum MistralModelMemory {
    private static let skipKey = "assistantMistralSkippedModels"
    private static let schemaKey = "assistantMistralJSONModeOnly"
    private static let skipDuration: TimeInterval = 30 * 60

    static func usable(_ models: [String]) -> [String] {
        let skipped = UserDefaults.standard.dictionary(forKey: skipKey) as? [String: Date] ?? [:]
        // Dates set further out than a skip lasts now (an older, longer
        // skip) count as over.
        let now = Date()
        let usable = models.filter {
            let until = skipped[$0] ?? .distantPast
            return until < now || until > now.addingTimeInterval(skipDuration)
        }
        // Never nothing: if every model was skipped, try them all again.
        return usable.isEmpty ? models : usable
    }

    static func skip(_ model: String) {
        var skipped = UserDefaults.standard.dictionary(forKey: skipKey) as? [String: Date] ?? [:]
        skipped[model] = Date().addingTimeInterval(skipDuration)
        UserDefaults.standard.set(skipped, forKey: skipKey)
    }

    /// Forgets everything (a new key).
    static func reset() {
        UserDefaults.standard.removeObject(forKey: skipKey)
        UserDefaults.standard.removeObject(forKey: schemaKey)
    }

    static var schemaUnsupported: Bool {
        get { UserDefaults.standard.bool(forKey: schemaKey) }
        set { UserDefaults.standard.set(newValue, forKey: schemaKey) }
    }
}
