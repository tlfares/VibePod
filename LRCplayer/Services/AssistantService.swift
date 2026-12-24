import Foundation
import FoundationModels
import SwiftUI

/// A message of the assistant's single conversation.
struct AssistantMessage: Identifiable, Codable, Equatable {
    enum Role: String, Codable { case user, assistant }

    var id = UUID()
    var role: Role
    var text: String
    var date = Date()
    /// What the assistant did, shown as cards under its answer.
    var receipts: [AssistantReceipt] = []
    var isError = false
    var viaVoice = false
    /// The answer asked something back: voice mode listens again.
    var expectsAnswer = false
    /// What can follow, offered under the last answer.
    var suggestions: [AssistantSuggestion]?
}

/// A next question offered under an answer: sent as it is, or put in the
/// field to finish ("Et pour …").
struct AssistantSuggestion: Codable, Equatable, Hashable {
    var title: String
    var text: String
    var sends = true
}

/// The answer being written. The model sends text in bursts; it's shown at
/// an even pace that follows it, each character fading in as it's reached,
/// so words come in smoothly however the model sends them.
@MainActor
final class AssistantLiveReply: ObservableObject, Identifiable {
    /// The message's, once it's done.
    let id = UUID()
    let questionID: UUID
    @Published private(set) var text = ""
    /// As shown: Markdown, with what's half written left out.
    @Published private(set) var styled = AttributedString()
    private(set) var isFinished = false
    /// When each character started fading in, in order. Counted in UTF-16,
    /// like the character indices of `Text.Layout`.
    private(set) var revealed: [TimeInterval] = []
    /// Where each paragraph starts in the text (SwiftUI counts characters
    /// from zero again in each one).
    private(set) var paragraphStarts = [0]
    private var length = 0
    private var cursor: Double = 0
    private var lastStep: TimeInterval?

    nonisolated static let fadeDuration: TimeInterval = 0.6

    init(questionID: UUID) {
        self.questionID = questionID
    }

    func update(_ text: String) {
        guard !isFinished, text != self.text else { return }
        self.text = text
        restyle(AssistantMarkdown.styled(text, isStreaming: true))
    }

    /// The whole answer, styled as its message will be.
    func finish(with text: String) {
        isFinished = true
        self.text = text
        restyle(AssistantMarkdown.styled(text))
    }

    private func restyle(_ new: AttributedString) {
        // Caught up: the next characters start now, not at the last step.
        if cursor >= Double(length) { lastStep = nil }
        var starts = [0]
        var offset = 0
        for unit in String(new.characters).utf16 {
            offset += 1
            if unit == 10 { starts.append(offset) }
        }
        paragraphStarts = starts
        styled = new
        length = offset
        if revealed.count > length {
            revealed.removeLast(revealed.count - length)
        }
        cursor = min(cursor, Double(length))
    }

    /// Moves the reveal on to `now`. Never slower than a quick read, faster
    /// the further behind: a burst comes in within a fraction of a second.
    func advance(to now: TimeInterval) {
        let step = lastStep.map { min(max(now - $0, 0), 0.1) } ?? 1.0 / 60
        lastStep = now
        let backlog = Double(length) - cursor
        guard backlog > 0 else { return }
        cursor = min(Double(length), cursor + max(50, backlog / 0.25) * step)
        let reached = Int(cursor)
        let from = revealed.count
        guard reached > from else { return }
        // Spread over the step, so a fast catch-up still ripples.
        for index in from..<reached {
            let fraction = Double(index - from + 1) / Double(reached - from)
            revealed.append(now - step * (1 - fraction))
        }
    }

    /// How many characters, from the start, are shown in full.
    func settledCount(at now: TimeInterval) -> Int {
        var low = 0
        var high = revealed.count
        while low < high {
            let middle = (low + high) / 2
            if now - revealed[middle] >= Self.fadeDuration { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// Everything written is shown in full: nothing to draw until more comes.
    func isIdle(at now: TimeInterval) -> Bool {
        revealed.count >= length && settledCount(at: now) >= length
    }

    /// Waits for the last characters to show (the view may be gone: the
    /// reveal moves on by itself).
    func settle() async {
        let deadline = Date.timeIntervalSinceReferenceDate + 4
        while !isIdle(at: Date.timeIntervalSinceReferenceDate), Date.timeIntervalSinceReferenceDate < deadline {
            advance(to: Date.timeIntervalSinceReferenceDate)
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
        }
    }
}

/// A card for something the assistant did (or waits to do).
struct AssistantReceipt: Identifiable, Codable, Equatable {
    enum Destination: Codable, Equatable {
        case playlist(UUID)
        case artist(String)
        case album(name: String, artist: String)

        var route: LibraryRoute {
            switch self {
            case let .playlist(id): .playlist(id)
            case let .artist(name): .artist(name)
            case let .album(name, artist): .album(AlbumID(name: name, artist: artist))
            }
        }
    }

    var id = UUID()
    var symbol: String
    var title: String
    var detail: String
    /// Artwork comes from the first of these.
    var songIDs: [UUID] = []
    var destination: Destination?
    /// A delete waiting for the user's yes.
    var awaitsConfirmation = false
    var isFailure = false
}

enum AssistantMode: String, Identifiable {
    case text
    case voice
    var id: Self { self }
}

/// Runs the conversation: asks the model for a plan, fetches what it looks
/// up, runs its actions on the library and the player, and keeps the one
/// conversation on disk.
@MainActor
final class AssistantService: ObservableObject {
    static let shared = AssistantService()

    @Published private(set) var messages: [AssistantMessage] = []
    @Published private(set) var isWorking = false
    /// What the assistant is busy with ("Checking your stats…").
    @Published private(set) var activity: String?
    /// A page an `open` action asked for; the sheet closes and shows it.
    @Published var requestedRoute: LibraryRoute?
    @Published private(set) var sleepTimerEnd: Date?
    @Published private(set) var stopsAtEndOfSong = false
    /// Which model answered last, for the sheet's subtitle.
    @Published private(set) var lastEngine: AssistantEngineKind?
    /// The last library question the app counted, for a follow-up.
    private var lastLibraryAsk: LibraryAsk?
    /// What each question of this run had the app do, for the next to build on.
    private var requests: [UUID: AssistantRequest] = [:]
    /// The playlist being made is one more, not a rework of the last.
    private var makesAnother = false
    /// The playlist the user's correction changes.
    private var correctedPlaylist: UUID?
    /// The answer being written, shown as it comes (text mode only).
    @Published private(set) var live: AssistantLiveReply?

    private var pending: AssistantAction?
    private var pendingReceiptID: UUID?
    /// The one song the turn before was about, and what this one is about.
    private var previousSubject: SongQuery?
    private var factsSubject: SongQuery?
    /// "Et Alors on danse ?": this one is about another song it names.
    private var namesSubject = false
    /// Which one: two playlists can have the same name.
    private var pendingPlaylistID: UUID?
    private var sleepTask: Task<Void, Never>?
    private var currentTask: Task<AssistantMessage?, Never>?

    private var libraryService: LibraryService { AppModel.shared.libraryService }
    private var player: MusicPlayerService { MusicPlayerService.shared }

    private static let fileURL: URL = {
        let folder = URL.applicationSupportDirectory.appending(path: "Assistant", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "conversation.json")
    }()

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([AssistantMessage].self, from: data) {
            messages = saved
        }
    }

    /// Whether any model can answer right now.
    var canAnswer: Bool { !AssistantEngines.available().isEmpty }

    /// The app's language (the phone's, or the one picked in the app's iOS Settings).
    nonisolated static var prefersFrench: Bool {
        Bundle.main.preferredLocalizations.first?.hasPrefix("fr") == true
    }

    // MARK: Conversation

    /// Sends the user's words; returns the assistant's answer.
    @discardableResult
    func send(_ text: String, viaVoice: Bool = false) async -> AssistantMessage? {
        await ask(text, viaVoice: viaVoice, at: nil)
    }

    /// Puts new words in place of a question the user sent: its answer goes,
    /// and a new one comes in its place. Later turns stay where they are.
    @discardableResult
    func edit(_ id: UUID, to text: String) async -> AssistantMessage? {
        guard !isWorking, let index = messages.firstIndex(where: { $0.id == id && $0.role == .user }) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        messages.removeSubrange(index..<turnEnd(after: index))
        save()
        return await ask(trimmed, viaVoice: false, at: index)
    }

    /// Takes back a question and its answer; if it's still being answered,
    /// stops there.
    func delete(_ id: UUID) {
        guard let index = messages.firstIndex(where: { $0.id == id && $0.role == .user }) else { return }
        if isWorking, index == messages.lastIndex(where: { $0.role == .user }) { cancel() }
        if live?.questionID == id { live = nil }
        messages.removeSubrange(index..<turnEnd(after: index))
        save()
    }

    /// The question still waiting for its answer.
    var waitingID: UUID? {
        guard isWorking, let last = messages.last, last.role == .user else { return nil }
        return last.id
    }

    /// Where the turn begun at `index` ends: at the next question.
    private func turnEnd(after index: Int) -> Int {
        messages[(index + 1)...].firstIndex { $0.role == .user } ?? messages.endIndex
    }

    /// Asks, appending the turn, or inserting it at `index` (an edit).
    private func ask(_ text: String, viaVoice: Bool, at index: Int?) async -> AssistantMessage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isWorking else { return nil }
        let history = recentTurns(in: index.map { Array(messages[..<$0]) } ?? messages)
        let question = AssistantMessage(role: .user, text: trimmed, viaVoice: viaVoice)
        if let index {
            messages.insert(question, at: min(index, messages.count))
            save()
        } else {
            append(question)
        }
        isWorking = true
        defer {
            isWorking = false
            activity = nil
        }

        var answer = localAnswer(to: trimmed)
        let answeredLocally = answer != nil
        if answer == nil {
            let task = Task { await self.answer(trimmed, history: history, viaVoice: viaVoice, questionID: question.id) }
            currentTask = task
            answer = await task.value
            currentTask = nil
        }
        // Stopped midway: what was written stays.
        if answer == nil, let live, !live.text.isEmpty {
            answer = AssistantMessage(id: live.id, role: .assistant, text: live.text)
        }
        if let live {
            if let answer, answer.id == live.id {
                // The last words fade in before the message takes its place.
                live.finish(with: answer.text)
                await live.settle()
            } else {
                withAnimation(.smooth(duration: 0.3)) { self.live = nil }
            }
        }
        // Taken back meanwhile: nothing to answer.
        guard var answer, let at = messages.firstIndex(where: { $0.id == question.id }) else {
            live = nil
            return nil
        }
        if !answeredLocally, !viaVoice {
            let french = AssistantLanguage.of(trimmed, earlier: history.map(\.user)) == .french
            answer.suggestions = suggestions(after: answer, french: french).nonEmpty
        }
        // The written answer becomes the message, drawn the same: no
        // animation, nothing moves.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if index == nil {
                append(answer)
            } else {
                messages.insert(answer, at: at + 1)
                save()
            }
            live = nil
        }
        return answer
    }

    /// The reply so far, from a model that writes it out.
    private func show(_ text: String, for questionID: UUID) {
        let text = String(text.drop { $0.isWhitespace || $0.isNewline })
        guard !text.isEmpty else { return }
        if let live, live.questionID == questionID {
            live.update(text)
        } else {
            let reply = AssistantLiveReply(questionID: questionID)
            reply.update(text)
            withAnimation(.smooth(duration: 0.3)) { live = reply }
        }
    }

    /// A reply shown as it came that won't be the answer (the model failed
    /// midway, or it was only a preamble to lookups).
    private func dropLiveReply() {
        guard live != nil else { return }
        withAnimation(.smooth(duration: 0.3)) { live = nil }
    }

    /// Stops waiting for the model (the sheet closed, or the user tapped stop).
    func cancel() {
        currentTask?.cancel()
    }

    /// Words that only tie a message to the previous one: "et pour",
    /// "pareil", "ça donne quoi".
    static let followUpWords: Set<String> = [
        "et", "and", "pour", "for", "chez", "pareil", "idem", "meme", "chose", "same", "thing", "what", "about", "how", "aussi", "also", "too",
        "alors", "then", "puis", "maintenant", "now", "ok", "okay", "quoi", "ca", "donne", "fait", "est", "c", "si", "if", "y", "t", "ya"
    ]

    /// A name the message gives that the library doesn't have: its
    /// capitalized words after the first ("et pour Radiohead").
    static func unknownName(in text: String) -> String? {
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "'’-"))).filter { !$0.isEmpty }
        var runs: [[String]] = []
        var run: [String] = []
        for word in words.dropFirst() {
            if word.first?.isUppercase == true {
                run.append(word)
            } else if !run.isEmpty {
                runs.append(run)
                run = []
            }
        }
        if !run.isEmpty { runs.append(run) }
        return runs.max { $0.count < $1.count }.map { $0.joined(separator: " ") }
    }

    /// Deletes the conversation.
    func clear() {
        cancel()
        lastLibraryAsk = nil
        requests = [:]
        live = nil
        messages = []
        pending = nil
        pendingReceiptID = nil
        try? FileManager.default.removeItem(at: Self.fileURL)
    }

    private func append(_ message: AssistantMessage) {
        messages.append(message)
        // Very long conversations only cost disk space: keep the last 200.
        if messages.count > 200 { messages.removeFirst(messages.count - 200) }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(messages) else { return }
        try? data.write(to: Self.fileURL, options: .atomic)
    }

    /// iCloud Sync: the conversation as another device left it.
    func replaceMessages(_ synced: [AssistantMessage]) {
        guard !isWorking, synced != messages else { return }
        messages = synced
        save()
    }

    /// The last exchanges, shortened: enough to follow up on, cheap to send.
    private func recentTurns(in messages: [AssistantMessage], limit: Int = 5) -> [AssistantTurn] {
        var turns: [AssistantTurn] = []
        var assistantText: String?
        for message in messages.reversed() where !message.isError {
            switch message.role {
            case .assistant:
                var text = message.text
                if !message.receipts.isEmpty {
                    text += " [did: " + message.receipts.map { "\($0.title) \($0.detail)" }.joined(separator: "; ") + "]"
                }
                assistantText = text
            case .user:
                if let reply = assistantText {
                    turns.append(AssistantTurn(user: String(message.text.prefix(300)), assistant: String(reply.prefix(400))))
                    assistantText = nil
                }
            }
            if turns.count == limit { break }
        }
        return turns.reversed()
    }

    // MARK: Model rounds

    private func answer(_ written: String, history: [AssistantTurn], viaVoice: Bool, questionID: UUID) async -> AssistantMessage? {
        let text = AssistantSlang.expanding(written)
        let engines = AssistantEngines.available()
        guard !engines.isEmpty else {
            return AssistantMessage(role: .assistant, text: Self.setupHint, isError: true)
        }
        // "What's playing": the app knows, no model to guess it from the library.
        if SongChat.asksNowPlaying(text) {
            let french = AssistantLanguage.of(text) == .french
            if let song = player.currentSong {
                return AssistantMessage(role: .assistant, text: french
                    ? "Tu écoutes « \(song.title) » de \(song.artist)."
                    : "You’re listening to “\(song.title)” by \(song.artist).")
            }
            return AssistantMessage(role: .assistant, text: french ? "Rien ne joue en ce moment." : "Nothing’s playing right now.")
        }
        activity = Self.prefersFrench ? "Réflexion…" : "Thinking…"

        var lookupResults: String?
        var engineIndex = 0
        var parse = AssistantLibrary(libraryService: libraryService, player: player).parse(text)
        // "Ajoutes-y Papaoutai": the title, when it's named whole.
        if parse.intent == nil, parse.partial.titles == nil, parse.artists.isEmpty, AssistantText.normalize(text).range(of: #"^((et|ok|and) )?(rajoute|ajoute|add)\b"#, options: .regularExpression) != nil,
           let song = AssistantLibrary(libraryService: libraryService, player: player).songNamed(in: text) {
            parse.partial.titles = song.titles
            parse.partial.artists = song.artists
        }
        // "Maintenant été 2024", "crées-en une playlist": the rest of the
        // request is in the questions just before. A remark in between ("cool")
        // doesn't make it forgotten.
        let asked = messages.prefix { $0.id != questionID }.filter { $0.role == .user }.suffix(3)
        let recent = asked.reversed().compactMap { self.requests[$0.id] }
        var before = recent.first
        // "Une playlist des deux": the artists of the two answers before.
        if AssistantText.normalize(text).range(of: #"\b(les deux|des deux|ces deux|both|the two|those two)\b"#, options: .regularExpression) != nil,
           (before?.queries.first?.artists?.count ?? 0) < 2 {
            let artists = recent.flatMap { $0.queries.flatMap { $0.artists ?? [] } }
            if Set(artists).count >= 2 { before = AssistantRequest(queries: [SongQuery(artists: Array(NSOrderedSet(array: artists)) as? [String])]) }
        }
        previousSubject = before?.queries.first.flatMap { $0.titles?.count == 1 ? $0 : nil }
        factsSubject = nil
        namesSubject = false
        if engines.first?.kind == .onDevice, AssistantMemory.request(in: text) == nil, !OnDeviceEngine.isAboutTaste(text),
           var step = AssistantFollowUp.step(parse, message: text, after: before) {
            var follows = true
            if case let .ifContinuing(inner) = step {
                step = inner
                follows = await OnDeviceEngine.continues(text, previous: asked.last?.text ?? "")
            }
            if Task.isCancelled { return nil }
            if follows, let message = await run(step, after: before, questionID: questionID, french: AssistantLanguage.of(text, earlier: history.map(\.user)) == .french, viaVoice: viaVoice) {
                lastEngine = .onDevice
                lastLibraryAsk = nil
                return message
            }
        }
        // Only the question just before can be followed up on.
        let previousAsk = lastLibraryAsk
        lastLibraryAsk = nil
        // "Et que Jonathan Mann" after a count: the same question about them.
        let asksAgain = previousAsk != nil && parse.intent == nil && !parse.asksToPlay && !LibraryFilter(parse).namesNothing
            && Set(parse.leftover).isSubset(of: AssistantFollowUp.known.union(Self.followUpWords)) && text.split(separator: " ").count <= 6
        var topic: AssistantTopic?
        var facts: String?
        if engines.contains(where: { $0.kind == .onDevice }) {
            var route = await OnDeviceEngine.route(text, previous: history.last?.user)
            // "That album", "cet artiste": the song playing's, never the whole library.
            let words = AssistantText.normalize(text)
            if words.range(of: #"\b(that|this|the same|cet|cette|ce meme|meme) (album|record|disque)\b"#, options: .regularExpression) != nil {
                route = AssistantRoute(topic: .aboutAlbum, name: "")
            } else if words.range(of: #"\b(that|this|the same|cet|cette|ce|meme) (artist|band|singer|artiste|groupe|chanteur|chanteuse)\b"#, options: .regularExpression) != nil {
                route = AssistantRoute(topic: .aboutArtist, name: "")
            }
            topic = route?.topic
            if OnDeviceEngine.plainQuestion(text) != nil, OnDeviceEngine.ordinal(in: words) == nil || previousAsk != nil {
                topic = .libraryCount
                route = nil
            } else if Set(words.split(separator: " ").map(String.init)).isSubset(of: ["merci", "thanks", "thank", "you", "cool", "ok", "okay", "super", "top", "genial", "parfait", "nice", "great", "lol", "mdr", "ptdr", "haha", "bravo", "beaucoup", "trop", "bien", "non", "oui", "no", "yes", "wow", "oh", "ah", "bof", "salut", "hello", "hi", "bonjour", "jure"]) {
                topic = .smallTalk
                route = AssistantRoute(topic: .smallTalk, name: "")
            } else if asksAgain {
                topic = .libraryCount
                route = nil
            } else if previousSubject != nil, words.hasPrefix("et ") || words.hasPrefix("and "), words.split(separator: " ").count <= 6,
                      let other = AssistantLibrary(libraryService: libraryService, player: player).songNamed(in: text) {
                previousSubject = other
                namesSubject = true
                topic = .aboutSong
                route = AssistantRoute(topic: .aboutSong, name: "")
            } else if previousSubject != nil, Self.asksAboutLyrics(words) || words.range(of: #"\b(parle de quoi|raconte quoi|it about|it mean|veut dire)\b"#, options: .regularExpression) != nil {
                topic = .aboutSong
                route = AssistantRoute(topic: .aboutSong, name: "")
            } else if topic == .libraryCount, words.hasPrefix("si ") || words.hasPrefix("if ") {
                // "Si ma bibliothèque était un animal": nothing to count.
                topic = .musicTalk
                route = AssistantRoute(topic: .musicTalk, name: "")
            }
            facts = await self.facts(for: text, parse: parse, route: route)
        }
        let aboutTaste = OnDeviceEngine.isAboutTaste(text)
        var plan: AssistantPlan?
        var lastError: Error?
        // Actions sent along with lookups: run with the final answer.
        var earlyActions: [AssistantAction] = []

        // A first answer, then at most two rounds of lookups, then one last
        // answer that can't ask for more (never a bare preamble).
        let lastRound = 3
        for round in 0...lastRound {
            var answered = false
            while engineIndex < engines.count {
                let engine = engines[engineIndex]
                let library = AssistantLibrary(libraryService: libraryService, player: player)
                // The small on-device context has no room to spare.
                let budget = aboutTaste && engine.kind != .onDevice ? engine.budget.talking : engine.budget
                var prompt = AssistantPrompt(
                    context: library.context(budget: budget) + extraContext(),
                    history: engine.kind == .onDevice ? Array(history.suffix(3)) : Array(history.suffix(AIProvider.current.assistantHistory)),
                    message: text,
                    lookupResults: lookupResults,
                    isVoice: viaVoice,
                    parse: parse,
                    facts: facts,
                    isAboutTaste: aboutTaste
                )
                prompt.topic = topic
                if !viaVoice {
                    prompt.onReply = { [weak self] reply in self?.show(reply, for: questionID) }
                }
                // Questions about the library are counted by the app, for any
                // shape the small model picks.
                if engine.kind == .onDevice, !Self.asksAboutLyrics(AssistantText.normalize(text)) {
                    let named = LibraryFilter(parse)
                    let period = OnDeviceEngine.period(in: AssistantText.normalize(text))
                    let french = AssistantLanguage.of(text, earlier: history.map(\.user)) == .french
                    prompt.libraryQuestions = LibraryQuestions(previous: previousAsk?.message, again: asksAgain ? previousAsk?.question : nil) { [weak self] question in
                        var ask = LibraryAsk(message: text, filter: named, period: period, question: question)
                        let place = OnDeviceEngine.ordinal(in: AssistantText.normalize(text))
                        if let previous = previousAsk, let place {
                            ask = previous
                            ask.skip = place - 1
                            ask.question.limit = 1
                        } else if let previous = previousAsk {
                            var relation = question.relation
                            // "Et pour TMBG", "pareil pour Stromae": a name and
                            // nothing else is the same question about it.
                            if asksAgain || !named.namesNothing && Set(parse.leftover).isSubset(of: Self.followUpWords) {
                                relation = .sameQuestionOtherSongs
                            }
                            switch relation {
                            case .newQuestion:
                                break
                            case .moreOfTheRanking where named.namesNothing:
                                // The next places of the same ranking ("and
                                // before 2010?" names songs: it's no "rest").
                                ask = previous
                                ask.skip = previous.skip + previous.shown
                                ask.question.limit = max(previous.question.limit, 10)
                            case .sameQuestionOtherSongs where named.namesNothing:
                                // Other songs the library doesn't have ("et
                                // pour Radiohead"): said so, not the previous
                                // ones again.
                                ask.period = period ?? previous.period
                                if let unknown = Self.unknownName(in: text) {
                                    ask.filter = LibraryFilter(artists: [unknown])
                                    ask.question = previous.question
                                } else {
                                    // No name at all: the same songs, asked
                                    // differently.
                                    ask.filter = previous.filter
                                }
                            case .sameQuestionOtherSongs:
                                // The same question, the names it gives in
                                // place of the previous ones.
                                ask.filter = previous.filter.overridden(by: named)
                                ask.question = previous.question
                                ask.period = period ?? previous.period
                                ask.message = (previous.message.components(separatedBy: " / ").last ?? previous.message) + " / " + text
                            default:
                                // What it leaves out comes from the previous one.
                                ask.filter = previous.filter.overridden(by: named)
                                ask.period = period ?? previous.period
                                ask.message = (previous.message.components(separatedBy: " / ").last ?? previous.message) + " / " + text
                            }
                        }
                        guard let answer = library.answer(ask.question, filter: ask.filter, skip: ask.skip, period: ask.period, french: french) else { return nil }
                        ask.shown = answer.shown
                        ask.songs = answer.songs
                        self?.lastLibraryAsk = ask
                        return answer
                    }
                }
                do {
                    plan = try await engine.plan(for: prompt).repaired()
                    lastEngine = engine.kind
                    answered = true
                    break
                } catch is CancellationError {
                    return nil
                } catch {
                    if Task.isCancelled { return nil }
                    // The next engine may do better (a refusal, a full context,
                    // a quota): fall through to it.
                    lastError = error
                    engineIndex += 1
                    dropLiveReply()
                }
            }
            guard answered, let current = plan else {
                // It was still looking things up: its first answer is only a
                // preamble, whose actions guessed ahead of the results.
                if plan?.lookups?.nonEmpty != nil { plan = nil }
                break
            }
            guard round < lastRound, let lookups = current.lookups?.nonEmpty else { break }
            dropLiveReply()
            // Actions on songs wait for the results (the final answer picks
            // the songs); the others (pause, skip…) can run with it.
            earlyActions += (current.actions ?? []).filter { $0.songs?.nonEmpty == nil }

            var results: [String] = []
            if round < lastRound - 1 {
                activity = Self.activity(for: lookups)
                let library = AssistantLibrary(libraryService: libraryService, player: player)
                await loadLyricsIndex(if: lookups.contains { $0.type == .subject || $0.songs?.about?.isEmpty == false }, for: lookups.compactMap(\.songs))
                for lookup in lookups.prefix(4) {
                    results.append(await library.run(lookup))
                }
            }
            if round >= lastRound - 2 {
                results.append("NO MORE LOOKUPS: write your complete final answer now with what you have.")
            }
            lookupResults = [lookupResults, results.joined(separator: "\n\n")].compactMap { $0 }.joined(separator: "\n\n")
            if Task.isCancelled { return nil }
        }

        guard var plan else {
            return AssistantMessage(role: .assistant, text: Self.describe(lastError), isError: true)
        }
        // The final answer usually repeats them; otherwise the early ones run.
        if plan.actions?.isEmpty ?? true, !earlyActions.isEmpty {
            plan.actions = earlyActions
        }
        await loadLyricsIndex(if: (plan.actions ?? []).contains { $0.songs?.contains { $0.about?.isEmpty == false } == true }, for: (plan.actions ?? []).flatMap { $0.songs ?? [] })
        if lastEngine == .onDevice, let actions = plan.actions {
            plan.actions = await readingSubjects(in: actions, subjects: parse.subjects)
        }
        if lastEngine == .onDevice, parse.newName == nil, let index = plan.actions?.firstIndex(where: { $0.type == .createPlaylist && $0.songs?.nonEmpty == nil }),
           !AssistantText.normalize(text).contains("vide"), !AssistantText.normalize(text).contains("empty") {
            // Says no song was chosen, rather than making an empty playlist.
            plan.actions?[index].songs = [SongQuery()]
        }
        // Songs only hinted at, or read as a title that doesn't exist: what
        // fits the words instead of nothing.
        if lastEngine == .onDevice, let index = plan.actions?.firstIndex(where: { [.createPlaylist, .playNow].contains($0.type) }), let action = plan.actions?[index] {
            let songs = action.songs ?? []
            let isBlank = songs.nonEmpty != nil && songs.allSatisfy { $0.isUnfiltered && $0.sort == nil }
            let isMissing = songs.nonEmpty != nil && songs.allSatisfy { $0.titles != nil && $0.artists == nil }
                && AssistantLibrary(libraryService: libraryService, player: player).resolve(songs).songs.isEmpty
            if isBlank || isMissing, text.split(separator: " ").count >= 4,
               // A word or two is a name they don't have ("joue Wejdene"), to say so.
               isBlank || parse.leftover.count >= 3, parse.newName == nil, let wish = await OnDeviceEngine.wish(in: text) {
                // What it does say stays: "3h", "sans Stromae".
                let wish = AssistantFollowUp.merge(parse.partial, over: wish)
                plan.actions?[index].songs = [wish]
                if action.type == .createPlaylist { plan.actions?[index].name = AssistantFollowUp.autoName([wish], title: nil) }
            }
        }
        // "Vas-y balance du son": asked to play, whatever it is.
        if lastEngine == .onDevice, plan.actions?.nonEmpty == nil, parse.asksToPlay, parse.query == nil, parse.unknown == nil, text.split(separator: " ").count <= 7 {
            var play = AssistantAction(type: .playNow)
            play.songs = [AssistantFollowUp.merge(parse.partial, over: await OnDeviceEngine.wish(in: text) ?? SongQuery(sort: .random, limit: 25))]
            plan.actions = [play]
            plan.reply = ""
            dropLiveReply()
        }
        let receipts = execute(plan.actions ?? [])
        if let action = plan.actions?.first, let songs = action.songs?.nonEmpty ?? parse.query.map({ [$0] }), action.type.needsSongs || action.type == .createPlaylist, !(receipts.allSatisfy(\.isFailure) && songs.allSatisfy { $0.titles != nil }) {
            var request = AssistantRequest(type: action.type, queries: songs, title: parse.listening?.title, dates: parse.listening)
            request.autoName = AssistantFollowUp.autoName(songs, title: request.title)
            request.subjects = parse.subjects
            request.playlistID = Self.playlistMade(receipts)
            requests[questionID] = request
        } else if plan.actions?.nonEmpty == nil {
            // Only asked about: "play them", "make it a playlist" can follow.
            if let songs = lastLibraryAsk?.songs ?? parse.query ?? factsSubject ?? AssistantLibrary(libraryService: libraryService, player: player).songNamed(in: text) ?? songOffered(in: plan.reply), !songs.isUnfiltered || songs.sort != nil {
                requests[questionID] = AssistantRequest(queries: [songs], title: parse.listening?.title, dates: parse.listening, subjects: parse.subjects)
            }
        }
        AssistantLibrary.readSubjects = [:]
        var reply = plan.reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if reply.isEmpty {
            reply = receipts.isEmpty ? (Self.prefersFrench ? "Je n'ai pas compris." : "I didn't get that.") : Self.reply(for: receipts)
        }
        // The reply is written before the app acts: a count or an artist it
        // names that the songs don't bear out gives way to the facts.
        if let facts = Self.factualReply(reply, receipts: receipts, songs: actedSongs, library: libraryService.songs) {
            reply = facts
        }
        // The model said it played something the library doesn't have.
        if !receipts.isEmpty, receipts.allSatisfy(\.isFailure) {
            reply = receipts.map(\.detail).joined(separator: " ")
        }
        let asks = plan.expectsAnswer == true || receipts.contains(where: \.awaitsConfirmation)
        // Shown as it was written: the message takes the place of what's on screen.
        return AssistantMessage(id: live?.id ?? UUID(), role: .assistant, text: reply, receipts: receipts, viaVoice: viaVoice, expectsAnswer: asks)
    }

    /// The song a reply puts forward in bold, for "ok, play it".
    private func songOffered(in reply: String?) -> SongQuery? {
        guard let reply else { return nil }
        let library = AssistantLibrary(libraryService: libraryService, player: player)
        for match in reply.matches(of: /\*\*([^*]+)\*\*/) {
            if let song = library.songNamed(in: String(match.1)) { return song }
        }
        return nil
    }

    private static func playlistMade(_ receipts: [AssistantReceipt]) -> UUID? {
        for receipt in receipts where !receipt.isFailure {
            if case let .playlist(id)? = receipt.destination { return id }
        }
        return nil
    }

    /// Does what the words, with the turn before, already say: no model has
    /// to guess it. Nil to leave the message to the model after all.
    private func run(_ step: AssistantStep, after before: AssistantRequest?, questionID: UUID, french: Bool, viaVoice: Bool) async -> AssistantMessage? {
        let library = AssistantLibrary(libraryService: libraryService, player: player)
        func reply(_ text: String, receipts: [AssistantReceipt] = [], asks: Bool = false) -> AssistantMessage {
            AssistantMessage(role: .assistant, text: text, receipts: receipts, viaVoice: viaVoice, expectsAnswer: asks || receipts.contains(where: \.awaitsConfirmation))
        }
        /// A subject's words, then the songs whose lines really talk about it.
        func reading(_ act: AssistantStep.Act) async -> [SongQuery] {
            guard act.queries.contains(where: { $0.about?.isEmpty == false }) else { return act.queries }
            var queries = act.queries
            for index in queries.indices {
                // Already widened with the turn before, unless it's a new subject.
                guard let about = queries[index].about, about == act.subjects, AssistantLibrary.language(in: about) == nil else { continue }
                queries[index].about = await OnDeviceEngine.lexicalField(of: about)
            }
            var action = AssistantAction(type: .createPlaylist)
            action.songs = queries
            await loadLyricsIndex(if: true, for: queries)
            return await readingSubjects(in: [action], subjects: act.subjects).first?.songs ?? queries
        }
        switch step {
        case .ifContinuing:
            return nil
        case let .say(inFrench, english):
            requests[questionID] = before
            return reply(french ? inFrench : english)
        case let .compare(artists):
            requests[questionID] = AssistantRequest(queries: [SongQuery(artists: artists)])
            return reply(library.compared(artists, french: french))
        case let .listened(dates, filter):
            let answer = library.listened(dates, filter: filter, french: french)
            requests[questionID] = AssistantRequest(queries: [answer.songs], title: dates.title, dates: dates, hours: answer.hours)
            return reply(answer.text)
        case let .askPlaylist(songs):
            requests[questionID] = AssistantRequest(type: .addToPlaylist, queries: songs, asksPlaylist: true)
            let names = libraryService.playlists.filter(\.takesSongs).suffix(6).reversed().map { "- " + $0.name }.joined(separator: "\n")
            return reply((french ? "À quelle playlist\u{00A0}?" : "Which playlist?") + (names.isEmpty ? "" : "\n\n" + names), asks: true)
        case let .list(act):
            let queries = await reading(act)
            var request = AssistantRequest(queries: queries, title: act.title, dates: act.dates, subjects: act.subjects)
            request.autoName = act.autoName
            requests[questionID] = act.isLook ? before : request
            return reply(library.shown(queries, title: act.title, french: french))
        case var .act(act):
            act.queries = await reading(act)
            var action = AssistantAction(type: act.type)
            action.songs = act.queries.nonEmpty
            action.name = act.name ?? act.autoName
            action.playlist = act.playlist
            if act.type == .addToPlaylist, act.playlist == "" {
                action.playlist = libraryService.playlists.last(where: \.takesSongs)?.name
            }
            correctedPlaylist = act.playlistID
            makesAnother = act.type == .createPlaylist && act.playlistID == nil
            if act.corrects, let made = libraryService.playlists.first(where: { $0.id == act.playlistID }), act.name == nil, made.name != before?.autoName, !made.isAutolist {
                // Named by the user since: the name stays.
                action.name = made.name
            }
            var actions = [action]
            if act.type == .sleepTimer {
                action.minutes = act.minutes
                action.songs = nil
                actions = [action]
                if let songs = act.queries.nonEmpty {
                    var play = AssistantAction(type: .playNow)
                    play.songs = songs
                    actions.append(play)
                }
            }
            let receipts = execute(actions)
            correctedPlaylist = nil
            makesAnother = false
            AssistantLibrary.readSubjects = [:]
            var request = AssistantRequest(type: act.type, queries: act.queries, title: act.title, dates: act.dates, subjects: act.subjects)
            request.autoName = act.type == .renamePlaylist ? nil : act.autoName
            // Nothing found this time: what was made before can still be changed.
            request.playlistID = Self.playlistMade(receipts) ?? act.playlistID
            if act.type == .renamePlaylist { request.type = .createPlaylist }
            if act.type != .deletePlaylist { requests[questionID] = request }
            let text = receipts.allSatisfy(\.isFailure) ? receipts.map(\.detail).joined(separator: " ") : Self.reply(for: receipts)
            return reply(text, receipts: receipts)
        }
    }

    /// For a playlist on a subject: the line of each song that says it.
    private static func reasons(for queries: [SongQuery], library: AssistantLibrary, keeping ids: [UUID]) -> [UUID: String] {
        let wanted = Set(ids)
        var lines: [UUID: String] = [:]
        for query in queries where query.about?.isEmpty == false {
            for (song, text) in library.subjectEvidence(for: query) where wanted.contains(song.id) && lines[song.id] == nil {
                if let text = text.nonEmptyString { lines[song.id] = text }
            }
        }
        return lines
    }

    /// What can follow an answer: the rest of its ranking, the same question
    /// for others, the playlist it made played.
    private func suggestions(after answer: AssistantMessage, french: Bool) -> [AssistantSuggestion] {
        guard !answer.isError else { return [] }
        var suggestions: [AssistantSuggestion] = []
        if let ask = lastLibraryAsk, ask.shown > 0 {
            if ask.shown >= ask.question.limit {
                let rest = french ? "Et le reste" : "And the rest"
                suggestions.append(AssistantSuggestion(title: rest, text: rest))
            }
            suggestions.append(AssistantSuggestion(title: french ? "Même question, autre artiste" : "Same for Another Artist", text: french ? "Et pour " : "And for ", sends: false))
        }
        for receipt in answer.receipts where !receipt.isFailure {
            guard case let .playlist(id)? = receipt.destination,
                  let playlist = libraryService.playlists.first(where: { $0.id == id }) else { continue }
            let play = (french ? "Joue " : "Play ") + playlist.name
            suggestions.append(AssistantSuggestion(title: play, text: play))
            break
        }
        return Array(suggestions.prefix(3))
    }

    /// The on-device model finds songs about a subject by its words, which
    /// also mean other things: it then reads a line of each and keeps those
    /// that really talk about it.
    private func readingSubjects(in actions: [AssistantAction], subjects: [String]) async -> [AssistantAction] {
        var actions = actions
        for a in actions.indices {
            guard var queries = actions[a].songs else { continue }
            for q in queries.indices {
                guard let words = queries[q].about, let first = words.first, AssistantLibrary.language(in: words) == nil else { continue }
                let evidence = AssistantLibrary(libraryService: libraryService, player: player).subjectEvidence(for: queries[q])
                guard !evidence.isEmpty else { continue }
                activity = Self.prefersFrench ? "Je lis les paroles…" : "Reading the lyrics…"
                let subject = subjects.isEmpty ? first : subjects.joined(separator: ", ")
                guard let kept = await OnDeviceEngine.keep(about: subject, evidence.map { ($0.song.title, $0.text) }) else { continue }
                if kept.isEmpty {
                    // None reads as being about it: the closest few.
                    queries[q].limit = min(queries[q].limit ?? 10, 10)
                } else {
                    AssistantLibrary.readSubjects[AssistantLibrary.subjectKey(words)] = Set(kept.map { evidence[$0].song.id })
                }
            }
            actions[a].songs = queries
        }
        return actions
    }

    /// What the on-device model can't look up by itself: the named artists'
    /// stats and albums, and the period a recap is about.
    private func facts(for text: String, parse: AssistantParse, route: AssistantRoute?) async -> String? {
        let library = AssistantLibrary(libraryService: libraryService, player: player)
        let words = AssistantText.normalize(text)
        let period = OnDeviceEngine.period(in: words)
        var parts: [String] = []
        if let route, let fetched = await routedFacts(route, text: text, words: words, parse: parse, period: period, library: library) {
            return "DATA looked up by the app for this question (true, use it to answer):\n" + fetched
        }
        // "Analyse les paroles de ce son": the small model gets the words
        // themselves, shorter, its context being small.
        if Self.asksAboutLyrics(words) {
            let query = parse.query.flatMap { $0.titles == nil ? nil : $0 } ?? SongQuery(nowPlaying: true)
            parts.append(library.songLyrics(query, limit: 1500))
            return parts.joined(separator: "\n\n")
        }
        if !parse.artists.isEmpty {
            let artists = SongQuery(artists: parse.artists)
            parts.append(await library.run(AssistantLookup(type: .stats, songs: artists, period: period)))
            parts.append(await library.run(AssistantLookup(type: .albums, songs: artists)))
        } else if let period {
            parts.append(await library.run(AssistantLookup(type: .stats, period: period)))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// The data a routed question needs, fetched from the app.
    private func routedFacts(_ route: AssistantRoute, text: String, words: String, parse: AssistantParse, period: StatsPeriod?, library: AssistantLibrary) async -> String? {
        let name = route.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = ["", "this song", "this", "ce son", "ce morceau", "the song playing", "the current song", "it"]
        // Only a name the message really has: the small model makes some up.
        let named = generic.contains(AssistantText.normalize(name)) || !words.contains(AssistantText.normalize(name)) ? nil : name
        let dates = DateFormatter()
        dates.dateFormat = "d MMMM yyyy"
        dates.locale = Locale(identifier: "en_US_POSIX")
        func details(_ song: Song) -> String {
            var line = library.describe(song) + ". \(song.playCount) plays, added \(dates.string(from: song.addedAt))"
            if let last = song.lastPlayedAt { line += ", last played \(dates.string(from: last))" }
            return line + ", \(Int(song.duration) / 60) min \(Int(song.duration) % 60) s long."
        }
        /// The song a name points to: "Title by Artist", "Title de Artist", or just a title.
        func song(named name: String?) -> Song? {
            guard let name else { return library.nowPlaying }
            var title = name, artist: String?
            for separator in [" by ", " de ", " - ", " — "] {
                if let range = name.range(of: separator, options: .caseInsensitive) {
                    title = String(name[..<range.lowerBound]); artist = String(name[range.upperBound...]); break
                }
            }
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: " “”\"'«»"))
            let query = SongQuery(titles: [title], artists: artist.map { [$0.trimmingCharacters(in: .whitespaces)] })
            return library.resolve(query).songs.first ?? library.resolve(SongQuery(titles: [title])).songs.first
        }
        switch route.topic {
        case .nowPlaying:
            guard let song = library.nowPlaying else { return "Nothing is playing right now." }
            return "Playing now, at \(Self.clock(player.currentTime)) of \(Self.clock(song.duration)) (\(player.isPlaying ? "playing" : "paused")): " + details(song)
                + "\n" + (await library.run(AssistantLookup(type: .queue))).split(separator: "\n").prefix(11).joined(separator: "\n")
        case .recentListening:
            return await library.run(AssistantLookup(type: .history))
        case .aboutSong:
            let points = words.range(of: #"\b(ca|cela|celui la|celle la|il|elle|it|that one)\b"#, options: .regularExpression) != nil
            let earlier = named == nil && (points || namesSubject || Self.asksAboutLyrics(words)) ? previousSubject.flatMap { library.resolve($0).songs.first } : nil
            guard let song = earlier ?? song(named: named) else { return named.map { "No song called “\($0)” in the library." } }
            factsSubject = SongQuery(titles: [song.title], artists: [LibraryIndex.artistName(for: song)])
            var text = details(song)
            if Self.asksAboutLyrics(words) || named == nil {
                text += "\n" + library.songLyrics(SongQuery(titles: [song.title], artists: [song.artist]), limit: 1500)
            }
            return text
        case .aboutArtist:
            let artists = parse.artists.isEmpty ? (named.map { [$0] } ?? library.nowPlaying.map { [LibraryIndex.artistName(for: $0)] } ?? []) : parse.artists
            guard !artists.isEmpty else { return nil }
            factsSubject = SongQuery(artists: artists)
            let playing = named == nil && parse.artists.isEmpty ? library.nowPlaying.map { "Playing now: " + details($0) + "\n\n" } ?? "" : ""
            let query = SongQuery(artists: artists)
            let found = library.resolve(query)
            guard !found.songs.isEmpty else { return "No songs by \(artists.joined(separator: ", ")) in the library." }
            let first = found.songs.map(\.addedAt).min().map { "First song added \(dates.string(from: $0))." } ?? ""
            return playing + [await library.run(AssistantLookup(type: .stats, songs: query, period: period)),
                    await library.run(AssistantLookup(type: .albums, songs: query)),
                    first,
                    (await library.run(AssistantLookup(type: .songs, songs: SongQuery(artists: artists, sort: .mostPlayed, limit: 15))))]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .aboutAlbum:
            let album = parse.query?.albums?.first ?? named ?? library.nowPlaying?.album
            guard let album else { return nil }
            let songs = library.resolve(SongQuery(albums: [album])).songs
            guard !songs.isEmpty else {
                // "Albums by X": an artist, not an album.
                let query = SongQuery(artists: [album])
                guard !library.resolve(query).songs.isEmpty else { return "No album called “\(album)” in the library." }
                return await library.run(AssistantLookup(type: .albums, songs: query))
            }
            factsSubject = SongQuery(albums: [songs[0].album])
            return "Album “\(songs[0].album)” — \(LibraryIndex.artistName(for: songs[0])), \(songs.count) songs in the library, \(songs.reduce(0) { $0 + $1.playCount }) plays:\n"
                + songs.sorted { $0.trackNumber < $1.trackNumber }.map { "- “\($0.title)”, \($0.playCount) plays" }.joined(separator: "\n")
        case .aboutPlaylist:
            let key = AssistantText.normalize(named ?? "")
            guard !key.isEmpty, let playlist = library.playlists.first(where: { AssistantText.normalize($0.name) == key })
                ?? library.playlists.first(where: { AssistantText.normalize($0.name).contains(key) || key.contains(AssistantText.normalize($0.name)) }) else {
                return "Playlists: " + library.playlists.map(\.name).joined(separator: ", ") + "."
            }
            let songs = playlist.songs.compactMap { libraryService.song(withID: $0) }
            var text = "Playlist “\(playlist.name)”, \(songs.count) songs"
            if let rules = playlist.autolist { text += ", an autolist (\(rules.selection.title)\(rules.caption.isEmpty ? "" : " · " + rules.caption))" }
            return text + ":\n" + songs.prefix(40).map { "- " + library.label($0) }.joined(separator: "\n") + (songs.count > 40 ? "\n- …" : "")
        case .listeningStats:
            return [await library.run(AssistantLookup(type: .stats, period: period ?? .week)),
                    (await library.run(AssistantLookup(type: .history))).split(separator: "\n").prefix(16).joined(separator: "\n")]
                .joined(separator: "\n\n")
        case .appHelp:
            return Self.appGuide
        case .libraryCount, .musicTalk, .smallTalk:
            return nil
        }
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// What VibePod can do and where, for "how do I…" questions.
    static let appGuide = """
    VibePod features and where to find them:
    - Player: tap the mini player. Lyrics button shows synced lyrics; the ··· menu has Ask About This Song, Wrong Video/Timing?, sharing and more. Swipe on the artwork to change songs.
    - Music videos: in the player, the video button shows the song's clip; touch and hold it to pick another video. Wrong Video/Timing? fixes the clip or its sync. You can also import your own video for a song.
    - Lyrics: synced lyrics play along; Search finds songs by their lyrics, and touching and holding a result offers Play from This Line.
    - Playlists tab: playlists, autolists (smart playlists that update by rules: most played, recently added, throwback, genres, years, mood…), and programs (a sequence of steps that play in order).
    - Labo (Library > Games/Labs): Mashup (vocals of one song over the music of another), A Cappella, Echoes and games. Mashup and A Cappella need the voice separation model, downloadable in Settings > Extras.
    - Stats: listening time, top songs and artists, year in music; ListenBrainz import and scrobbling in Settings.
    - Settings: tint, appearance, Assistant engine (Apple Intelligence or Groq), Extras, About (feedback form).
    - Assistant: ask anything about the library, make playlists by theme, play songs, get recaps.
    """

    /// Asks what a song's words say (paroles, lyrics, texte, "ça parle de quoi").
    static func asksAboutLyrics(_ words: String) -> Bool {
        ["paroles", "lyrics", "le texte", "ca parle de quoi", "parle de quoi", "what is it about", "what s it about", "what does it mean", "ca veut dire quoi"]
            .contains { AssistantText.containsWords(words, $0) }
    }

    /// An answer for actions the model didn't word: what the receipts say.
    private static func reply(for receipts: [AssistantReceipt]) -> String {
        let french = prefersFrench
        if let waiting = receipts.first(where: \.awaitsConfirmation) {
            return waiting.title + (french ? " Dis oui pour confirmer." : " Say yes to confirm.")
        }
        let lines = receipts.map { $0.detail.isEmpty ? $0.title : "\($0.title) : \($0.detail)" }
        return lines.joined(separator: "\n").replacingOccurrences(of: " : ", with: french ? " : " : ": ")
    }

    /// The state the library context doesn't know about.
    private func extraContext() -> String {
        var lines: [String] = []
        let memories = AssistantMemory.shared.items
        if !memories.isEmpty {
            lines.append("You remember, because the user asked you to (their words): " + memories.suffix(30).map { "“\($0.text)”" }.joined(separator: "; ") + ".")
        }
        if let pending {
            lines.append("Pending confirmation: \(pending.type.rawValue) \(pending.playlist ?? pending.name ?? ""). A yes is confirm, a no is cancel.")
        }
        let made = conversationPlaylists()
        if !made.isEmpty {
            lines.append("Playlists you made in this conversation: " + made.prefix(5).map { "“\($0.name)” (\($0.songs.count) songs)" }.joined(separator: ", ")
                + ". To adjust or redo one, send createPlaylist with playlist set to its name: its songs are replaced, no new playlist. Small changes can be addToPlaylist or removeFromPlaylist.")
        }
        if let sleepTimerEnd {
            lines.append("Sleep timer: pauses at \(sleepTimerEnd.formatted(date: .omitted, time: .shortened)).")
        } else if stopsAtEndOfSong {
            lines.append("Sleep timer: pauses at the end of this song.")
        }
        return lines.isEmpty ? "" : "\n" + lines.joined(separator: "\n")
    }

    private static func activity(for lookups: [AssistantLookup]) -> String {
        let french = prefersFrench
        switch lookups.first?.type {
        case .stats, .history: return french ? "Je regarde tes stats…" : "Checking your stats…"
        case .lyrics: return french ? "Je fouille les paroles…" : "Searching the lyrics…"
        case .songLyrics: return french ? "Je lis les paroles…" : "Reading the lyrics…"
        case .queue: return french ? "Je regarde la file d'attente…" : "Looking at the queue…"
        case .themes: return french ? "Je parcours les thèmes des paroles…" : "Going through the lyrics' themes…"
        case .subject: return french ? "Je cherche dans les paroles…" : "Searching the lyrics…"
        default: return french ? "Je fouille ta bibliothèque…" : "Searching your library…"
        }
    }

    private static var setupHint: String {
        prefersFrench
            ? "Pour me parler, active Apple Intelligence dans Réglages, ou ajoute une clé \(AIProvider.current.name) dans Réglages › Outils › Fonctions IA."
            : "To talk to me, turn on Apple Intelligence in Settings, or add a \(AIProvider.current.name) key in Settings › Tools › AI Features."
    }

    private static func describe(_ error: Error?) -> String {
        let french = prefersFrench
        let key = AIProvider.current.name
        let refused = french ? "Apple Intelligence a refusé de répondre à ça. Ajoute une clé \(key) pour aller plus loin." : "Apple Intelligence wouldn't answer that one. A \(key) key lets me go further."
        let tooLong = french ? "Ta bibliothèque est trop grande pour le modèle sur l'appareil. Une clé \(key) m'aiderait." : "Your library is too big for the on-device model. A \(key) key would help."
        let busy = french ? "Apple Intelligence est occupé, réessaie dans un instant." : "Apple Intelligence is busy, try again in a moment."
        if #available(iOS 27.0, *) {
            if let error = error as? LanguageModelError {
                switch error {
                case .guardrailViolation, .refusal: return refused
                case .contextSizeExceeded: return tooLong
                case .rateLimited, .timeout: return busy
                case .unsupportedLanguageOrLocale:
                    return french ? "Apple Intelligence ne parle pas encore cette langue." : "Apple Intelligence doesn't speak this language yet."
                default: break
                }
            }
            if let error = error as? PrivateCloudComputeLanguageModel.Error {
                switch error {
                case let .quotaLimitReached(quota):
                    let back = quota.resetDate.map { $0.formatted(date: .omitted, time: .shortened) }
                    if french {
                        return "Tu as atteint la limite du jour d’Apple Intelligence" + (back.map { ", elle revient à \($0)." } ?? ".")
                    }
                    return "You've reached today's Apple Intelligence limit" + (back.map { ". It resets at \($0)." } ?? ".")
                case .networkFailure, .serviceUnavailable:
                    return french ? "Apple Intelligence n'est pas joignable pour l'instant. Vérifie ta connexion." : "Apple Intelligence can't be reached right now. Check your connection."
                @unknown default: break
                }
            }
        } else if let error = error as? LanguageModelSession.GenerationError {
            // Before iOS 27, the session's own errors.
            switch error {
            case .guardrailViolation, .refusal: return refused
            case .exceededContextWindowSize: return tooLong
            case .rateLimited: return busy
            default: break
            }
        }
        if let error = error as? MistralError, case .rateLimited = error {
            return french ? "\(key) limite les requêtes pour l'instant. Réessaie dans une minute." : MistralError.rateLimited.localizedDescription
        }
        return error?.localizedDescription ?? (french ? "Je n'ai pas pu répondre." : "I couldn't answer.")
    }

    // MARK: Without the model

    /// Plain commands and yes/no to a pending question: no need to ask a
    /// model (nor spend a Mistral request).
    private func localAnswer(to text: String) -> AssistantMessage? {
        let words = AssistantText.normalize(text)
            .split(separator: " ")
            .filter { !["please", "stp", "svp", "s il te plait", "the", "la", "le", "music", "musique", "song", "chanson", "son", "hey", "mets", "met"].contains($0) }
            .joined(separator: " ")
        let french = Self.prefersFrench

        if pending != nil {
            if ["yes", "yeah", "yep", "ok", "okay", "sure", "do it", "confirm", "oui", "ouais", "vas y", "confirme", "d accord", "carrement", "go"].contains(words) {
                let receipts = execute([AssistantAction(type: .confirm)])
                return AssistantMessage(role: .assistant, text: french ? "C'est fait." : "Done.", receipts: receipts)
            }
            if ["no", "nope", "cancel", "never mind", "non", "annule", "laisse tomber", "nan"].contains(words) {
                _ = execute([AssistantAction(type: .cancel)])
                return AssistantMessage(role: .assistant, text: french ? "OK, je ne touche à rien." : "OK, I'll leave it.")
            }
        }

        let commands: [(Set<String>, AssistantActionType, String, String)] = [
            (["pause", "stop", "arrete", "stoppe", "coupe", "pause la"], .pause, "En pause.", "Paused."),
            (["play", "resume", "continue", "reprends", "lecture", "relance", "joue"], .resume, "C'est reparti.", "Playing."),
            (["next", "skip", "suivant", "suivante", "passe", "next track", "skip it", "passe la", "zappe"], .skip, "Au suivant.", "Skipped."),
            (["previous", "back", "go back", "precedent", "precedente", "reviens"], .previous, "Retour en arrière.", "Going back."),
        ]
        // "Joue-le" after an answer: those songs, not the paused one.
        let pointsAtSongs = AssistantText.normalize(text).range(of: #"\b(le|la|les|it|them)$"#, options: .regularExpression) != nil
            && messages.filter { $0.role == .user }.suffix(4).contains { requests[$0.id] != nil }
        for (phrases, type, frenchReply, englishReply) in commands where phrases.contains(words) {
            if type == .resume, pointsAtSongs { continue }
            let receipts = execute([AssistantAction(type: type)])
            return AssistantMessage(role: .assistant, text: french ? frenchReply : englishReply, receipts: receipts)
        }

        // "Who are you": the small model took itself for the artist playing.
        let asksWho: [(Set<String>, Bool)] = [
            (["t es qui", "tu es qui", "qui es tu", "qui t es", "t es quoi", "tu es quoi", "c est quoi toi", "tu t appelles comment", "comment tu t appelles", "tu sers a quoi", "tu fais quoi", "tu peux faire quoi", "qu est ce que tu sais faire"], true),
            (["who are you", "who r u", "what are you", "what s your name", "what is your name", "what can you do", "what do you do"], false),
        ]
        for (phrases, isFrench) in asksWho where phrases.contains(words) {
            return AssistantMessage(role: .assistant, text: isFrench
                ? "Je suis l’assistant de VibePod, une IA qui connaît ta bibliothèque. Je peux lancer des sons, faire des playlists, gérer la file d’attente et te parler de tes écoutes."
                : "I’m VibePod’s assistant, an AI that knows your library. I can play songs, make playlists, manage the queue and talk about your listening.")
        }
        return nil
    }

    // MARK: Actions

    func confirmPending() {
        let receipts = execute([AssistantAction(type: .confirm)])
        append(AssistantMessage(role: .assistant, text: Self.prefersFrench ? "C'est fait." : "Done.", receipts: receipts))
    }

    func cancelPending() {
        _ = execute([AssistantAction(type: .cancel)])
        append(AssistantMessage(role: .assistant, text: Self.prefersFrench ? "OK, je ne touche à rien." : "OK, I'll leave it."))
    }

    /// Whether this receipt still waits for the user's yes.
    func isAwaiting(_ receipt: AssistantReceipt) -> Bool {
        receipt.awaitsConfirmation && receipt.id == pendingReceiptID && pending != nil
    }

    /// Runs actions outside a conversation (Siri, Shortcuts), with the same
    /// code as the assistant's own.
    func perform(_ actions: [AssistantAction]) -> [AssistantReceipt] { execute(actions) }

    /// Songs asked by subject are found in their lyrics too: the lyrics
    /// Search reads, read first (off the main thread, once per file).
    private func loadLyricsIndex(if needed: Bool, for queries: [SongQuery]) async {
        guard needed else { return }
        let service = libraryService
        let files = service.songs.compactMap { song in
            LyricsTextIndex.shared.needsLoading(song) ? service.resolvedLyricsURL(for: song).map { (song, $0) } : nil
        }
        if !files.isEmpty {
            await Task.detached(priority: .userInitiated) { LyricsTextIndex.shared.load(files) }.value
        }
        // "En français": each song's language, read ahead too.
        for query in queries {
            guard let about = query.about?.nonEmpty, let language = AssistantLibrary.language(in: about) else { continue }
            activity = Self.prefersFrench ? "Je lis les paroles…" : "Reading the lyrics…"
            let songs = query.artists == nil ? service.songs
                : AssistantLibrary(libraryService: libraryService, player: player).resolve(SongQuery(artists: query.artists)).songs
            await LyricsTextIndex.shared.prepareLanguages(of: songs, lines: AssistantLibrary.asksWholeSongs(about) ? nil : language)
        }
    }

    /// The songs the last actions played or put in a playlist.
    private var actedSongs: [Song] = []

    private static var isBench: Bool {
        #if DEBUG
        AssistantBench.isRunning
        #else
        false
        #endif
    }

    private func execute(_ actions: [AssistantAction]) -> [AssistantReceipt] {
        let library = AssistantLibrary(libraryService: libraryService, player: player)
        actedSongs = []
        var receipts: [AssistantReceipt] = []
        let french = Self.prefersFrench

        func failure(_ resolution: AssistantLibrary.Resolution, _ queries: [SongQuery]) -> AssistantReceipt {
            let what = resolution.missing.nonEmpty?.joined(separator: ", ") ?? queries.map(\.summary).joined(separator: ", ")
            return AssistantReceipt(
                symbol: "questionmark.circle",
                title: french ? "Introuvable" : "Not found",
                detail: french ? "Rien trouvé pour \(what) dans ta bibliothèque." : "Nothing for \(what) in your library.",
                isFailure: true
            )
        }

        for action in actions.prefix(8) {
            let queries = action.songs ?? []
            switch action.type {
            case .playNow, .playNext, .playLater:
                let resolution = library.resolve(queries)
                actedSongs += resolution.songs
                guard !resolution.songs.isEmpty else {
                    receipts.append(failure(resolution, queries))
                    continue
                }
                // A mix is the assistant's own order, played as is: the app's
                // shuffle stays off and the preview shows what plays first.
                let ordered = queries.contains { [.mostPlayed, .leastPlayed, .recentlyPlayed, .recentlyAdded, .newest, .oldest, .title, .libraryOrder, .mostEnergetic, .calmest].contains($0.sort) || $0.versions == true || $0.albums != nil || $0.playlists != nil }
                let mixes = action.shuffle ?? !ordered
                // Random queries already come mixed, spread across albums.
                let alreadyMixed = queries.allSatisfy { ($0.sort == nil || $0.sort == .random) && $0.titles == nil && $0.albums == nil && $0.playlists == nil }
                var songs = Array(resolution.songs.prefix(500))
                if mixes, !alreadyMixed { songs.shuffle() }
                let symbol: String
                let title: String
                switch action.type {
                case .playNow:
                    if !Self.isBench { player.play(songs, shuffled: false) }
                    symbol = mixes ? "shuffle" : "play.fill"
                    title = french ? "Lecture" : "Playing"
                case .playNext:
                    for song in songs.prefix(Self.isBench ? 0 : 100) { player.addNextToQueue(song: song) }
                    symbol = "text.line.first.and.arrowtriangle.forward"
                    title = french ? "Ensuite" : "Playing Next"
                default:
                    if Self.isBench {
                        // Nothing plays.
                    } else if player.queue.isEmpty {
                        player.play(songs, shuffled: false)
                    } else {
                        for song in songs.prefix(300) { player.addToQueue(song: song) }
                    }
                    symbol = "text.line.last.and.arrowtriangle.forward"
                    title = french ? "Ajouté à la file" : "Added to Queue"
                }
                receipts.append(AssistantReceipt(symbol: symbol, title: title, detail: Self.songsDetail(songs, queries, missing: resolution.missing), songIDs: songs.prefix(4).map(\.id)))

            case .createPlaylist:
                let name = action.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyString
                    ?? queries.first?.summary.nonEmptyString
                    ?? (french ? "Ma playlist" : "My Playlist")
                // "My most played", "my latest additions": they change on their
                // own, so an Autolist, said or not. Dates in the past don't.
                let livesOn = action.autoUpdate == nil && [.mostPlayed, .leastPlayed, .recentlyPlayed, .recentlyAdded, .neverPlayed, .forgotten].contains(queries.first?.sort)
                let rules = (action.autoUpdate == true || livesOn) && queries.count == 1 ? library.autolistRules(for: queries[0], name: name) : nil
                // An adjustment to a playlist made earlier in this conversation
                // reworks that one instead of adding a near copy.
                if !makesAnother, let target = libraryService.playlists.first(where: { $0.id == correctedPlaylist })
                    ?? revisedPlaylist(named: action.playlist, newName: name, library: library) {
                    if target.isAutolist, let rules {
                        libraryService.updateAutolist(id: target.id, rules: rules)
                        let updated = libraryService.playlists.first { $0.id == target.id } ?? target
                        receipts.append(AssistantReceipt(
                            symbol: "wand.and.stars",
                            title: french ? "Autolist modifiée" : "Autolist Updated",
                            detail: "\(updated.name) · \(Self.count(updated.songs.count))",
                            songIDs: Array(updated.songs.prefix(4)),
                            destination: .playlist(target.id)
                        ))
                        continue
                    }
                    if !target.isAutolist {
                        guard !queries.contains(where: \.isUnfiltered) else {
                            receipts.append(Self.unchosenSongs())
                            continue
                        }
                        let resolution = library.resolve(queries)
                        actedSongs += resolution.songs
                        guard !resolution.songs.isEmpty else {
                            receipts.append(failure(resolution, queries))
                            continue
                        }
                        if let newName = action.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyString, newName != target.name {
                            libraryService.renamePlaylist(target, name: newName)
                        }
                        let ids = Array(resolution.songs.prefix(500).map(\.id))
                        libraryService.setPlaylistSongOrder(playlistId: target.id, songIds: ids)
                        PlaylistReasons.set(Self.reasons(for: queries, library: library, keeping: ids), for: target.id)
                        let updatedName = libraryService.playlists.first { $0.id == target.id }?.name ?? target.name
                        receipts.append(AssistantReceipt(
                            symbol: "music.note.list",
                            title: french ? "Playlist modifiée" : "Playlist Updated",
                            detail: "\(updatedName) · \(Self.count(ids.count))",
                            songIDs: Array(ids.prefix(4)),
                            destination: .playlist(target.id)
                        ))
                        continue
                    }
                }
                if let rules {
                    let playlist = libraryService.createAutolist(rules)
                    receipts.append(AssistantReceipt(
                        symbol: "wand.and.stars",
                        title: french ? "Autolist créée" : "Autolist Created",
                        detail: "\(playlist.name) · \(Self.count(playlist.songs.count))",
                        songIDs: Array(playlist.songs.prefix(4)),
                        destination: .playlist(playlist.id)
                    ))
                    continue
                }
                let resolution = library.resolve(queries)
                actedSongs += resolution.songs
                guard !resolution.songs.isEmpty || queries.isEmpty else {
                    receipts.append(failure(resolution, queries))
                    continue
                }
                // Nothing chose the songs: not the whole library as a playlist.
                guard !queries.contains(where: \.isUnfiltered) else {
                    receipts.append(Self.unchosenSongs())
                    continue
                }
                let palette = CoverPalette.allCases.randomElement() ?? .allCases[0]
                let playlist = libraryService.createPlaylist(name: name, cover: .generated(palette))
                let ids = Array(resolution.songs.prefix(500).map(\.id))
                if !ids.isEmpty { libraryService.setPlaylistSongOrder(playlistId: playlist.id, songIds: ids) }
                PlaylistReasons.set(Self.reasons(for: queries, library: library, keeping: ids), for: playlist.id)
                receipts.append(AssistantReceipt(
                    symbol: "music.note.list",
                    title: french ? "Playlist créée" : "Playlist Created",
                    detail: "\(playlist.name) · \(Self.count(ids.count))",
                    songIDs: Array(ids.prefix(4)),
                    destination: .playlist(playlist.id)
                ))

            case .addToPlaylist, .removeFromPlaylist:
                guard let playlist = action.playlist.flatMap(library.playlist(named:)) else {
                    receipts.append(Self.missingPlaylist(action.playlist))
                    continue
                }
                guard !playlist.isAutolist else {
                    receipts.append(AssistantReceipt(
                        symbol: "wand.and.stars",
                        title: playlist.name,
                        detail: french ? "Une Autolist choisit ses titres seule : modifie plutôt ses règles." : "An Autolist picks its own songs: edit its rules instead.",
                        destination: .playlist(playlist.id),
                        isFailure: true
                    ))
                    continue
                }
                if let lab = playlist.lab {
                    let kept = lab.name.lowercased()
                    receipts.append(AssistantReceipt(
                        symbol: lab.symbol,
                        title: playlist.name,
                        detail: french ? "Cette playlist garde tous tes \(kept), et rien d’autre." : "This playlist keeps all your \(kept), and nothing else.",
                        destination: .playlist(playlist.id),
                        isFailure: true
                    ))
                    continue
                }
                let resolution = library.resolve(queries)
                actedSongs += resolution.songs
                guard !resolution.songs.isEmpty else {
                    receipts.append(failure(resolution, queries))
                    continue
                }
                let adding = action.type == .addToPlaylist
                let songs = resolution.songs.filter { playlist.songs.contains($0.id) != adding }
                for song in songs.prefix(500) {
                    if adding {
                        libraryService.addSongToPlaylist(songId: song.id, playlistId: playlist.id)
                    } else {
                        libraryService.removeSongFromPlaylist(songId: song.id, playlistId: playlist.id)
                    }
                }
                receipts.append(AssistantReceipt(
                    symbol: adding ? "text.badge.plus" : "text.badge.minus",
                    title: adding ? (french ? "Ajouté à \(playlist.name)" : "Added to \(playlist.name)") : (french ? "Retiré de \(playlist.name)" : "Removed from \(playlist.name)"),
                    detail: songs.isEmpty ? (french ? "Rien à changer." : "Nothing to change.") : Self.songsDetail(songs, queries, missing: resolution.missing),
                    songIDs: songs.prefix(4).map(\.id),
                    destination: .playlist(playlist.id)
                ))

            case .renamePlaylist:
                guard let playlist = libraryService.playlists.first(where: { $0.id == correctedPlaylist }) ?? action.playlist.flatMap(library.playlist(named:)),
                      let name = action.name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyString else {
                    receipts.append(Self.missingPlaylist(action.playlist))
                    continue
                }
                if var rules = playlist.autolist {
                    rules.customName = name
                    libraryService.updateAutolist(id: playlist.id, rules: rules)
                } else {
                    libraryService.renamePlaylist(playlist, name: name)
                }
                receipts.append(AssistantReceipt(symbol: "pencil", title: french ? "Renommée" : "Renamed", detail: "\(playlist.name) → \(name)", destination: .playlist(playlist.id)))

            case .deletePlaylist:
                guard let playlist = libraryService.playlists.first(where: { $0.id == correctedPlaylist }) ?? action.playlist.flatMap(library.playlist(named:)) else {
                    receipts.append(Self.missingPlaylist(action.playlist))
                    continue
                }
                var waiting = action
                waiting.playlist = playlist.name
                pending = waiting
                pendingPlaylistID = playlist.id
                let receipt = AssistantReceipt(
                    symbol: "trash",
                    title: french ? "Supprimer \(playlist.name) ?" : "Delete \(playlist.name)?",
                    detail: Self.count(playlist.songs.count),
                    songIDs: Array(playlist.songs.prefix(4)),
                    awaitsConfirmation: true
                )
                pendingReceiptID = receipt.id
                receipts.append(receipt)

            case .confirm:
                guard let waiting = pending else { continue }
                pending = nil
                pendingReceiptID = nil
                if waiting.type == .deletePlaylist, let playlist = libraryService.playlists.first(where: { $0.id == pendingPlaylistID }) {
                    libraryService.deletePlaylist(playlist)
                    receipts.append(AssistantReceipt(symbol: "trash", title: french ? "Supprimée" : "Deleted", detail: playlist.name))
                }

            case .cancel:
                pending = nil
                pendingReceiptID = nil

            case .remember:
                guard let note = action.note?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyString else { continue }
                AssistantMemory.shared.add(note)
                receipts.append(AssistantReceipt(symbol: "bookmark.fill", title: french ? "Retenu" : "Remembered", detail: note))

            case .forget:
                guard let item = action.note.flatMap(AssistantMemory.shared.item(matching:)) else {
                    receipts.append(AssistantReceipt(
                        symbol: "bookmark.slash",
                        title: french ? "Rien à oublier" : "Nothing to forget",
                        detail: french ? "Je n'avais rien retenu de tel." : "I hadn't remembered anything like that.",
                        isFailure: true
                    ))
                    continue
                }
                AssistantMemory.shared.remove(item)
                receipts.append(AssistantReceipt(symbol: "bookmark.slash", title: french ? "Oublié" : "Forgotten", detail: item.text))

            case .removeFromQueue:
                let ids = Set(library.resolve(queries).songs.map(\.id))
                var removed = 0
                for index in player.queue.indices.reversed() where index > player.currentIndex && ids.contains(player.queue[index].id) {
                    player.removeFromQueue(at: index)
                    removed += 1
                }
                receipts.append(AssistantReceipt(symbol: "minus.circle", title: french ? "Retiré de la file" : "Removed from Queue", detail: Self.count(removed)))

            case .clearQueue:
                let upcoming = player.queue.count - player.currentIndex - 1
                for index in player.queue.indices.reversed() where index > player.currentIndex {
                    player.removeFromQueue(at: index)
                }
                receipts.append(AssistantReceipt(symbol: "xmark.circle", title: french ? "File vidée" : "Queue Cleared", detail: Self.count(max(0, upcoming))))

            case .pause:
                player.pause()
                receipts.append(Self.control("pause.fill", french ? "Pause" : "Paused"))
            case .resume:
                guard player.currentSong != nil || !player.queue.isEmpty else {
                    // Nothing to resume: play the whole library, shuffled.
                    if !Self.isBench { player.play(libraryService.songs, shuffled: true) }
                    receipts.append(Self.control("shuffle", french ? "Toute ta bibliothèque, en aléatoire" : "Your whole library, shuffled"))
                    continue
                }
                player.play()
                receipts.append(Self.control("play.fill", french ? "Lecture" : "Playing"))
            case .skip:
                player.next()
                receipts.append(Self.control("forward.fill", french ? "Suivant" : "Skipped"))
            case .previous:
                player.skipToPreviousTrack()
                receipts.append(Self.control("backward.fill", french ? "Précédent" : "Previous"))
            case .restart:
                player.seek(to: 0)
                receipts.append(Self.control("backward.end.fill", french ? "Depuis le début" : "From the Top"))
            case .shuffleOn, .shuffleOff:
                let on = action.type == .shuffleOn
                if (player.shuffleMode == .on) != on { player.toggleShuffle() }
                receipts.append(Self.control("shuffle", on ? (french ? "Aléatoire activé" : "Shuffle On") : (french ? "Aléatoire désactivé" : "Shuffle Off")))
            case .repeatOff, .repeatAll, .repeatOne:
                let wanted: RepeatMode = action.type == .repeatOff ? .off : action.type == .repeatAll ? .all : .one
                for _ in 0..<3 where player.repeatMode != wanted { player.toggleRepeat() }
                let symbol = wanted == .one ? "repeat.1" : "repeat"
                let title = switch wanted {
                case .off: french ? "Répétition désactivée" : "Repeat Off"
                case .all: french ? "Répéter tout" : "Repeat All"
                case .one: french ? "Répéter ce titre" : "Repeat One"
                }
                receipts.append(Self.control(symbol, title))

            case .sleepTimer:
                let minutes = max(0, action.minutes ?? 0)
                startSleepTimer(minutes: minutes)
                receipts.append(Self.control("moon.zzz.fill", minutes == 0
                    ? (french ? "Pause à la fin de ce titre" : "Pausing at the end of this song")
                    : (french ? "Pause dans \(minutes) min" : "Pausing in \(minutes) min")))
            case .cancelSleepTimer:
                stopSleepTimer()
                receipts.append(Self.control("moon.zzz", french ? "Minuteur annulé" : "Sleep Timer Off"))

            case .open:
                guard let destination = destination(for: queries.first, playlist: action.playlist, library: library) else {
                    receipts.append(failure(library.resolve(queries), queries))
                    continue
                }
                requestedRoute = destination.route
                receipts.append(AssistantReceipt(symbol: "arrow.up.forward.square", title: french ? "Ouvert" : "Opened", detail: Self.title(of: destination), destination: destination))
            }
        }
        return receipts
    }

    /// Playlists the assistant made or reworked in this conversation and
    /// that still exist, the latest first.
    private func conversationPlaylists() -> [Playlist] {
        let titles: Set<String> = [
            "Playlist créée", "Playlist Created", "Autolist créée", "Autolist Created",
            "Playlist modifiée", "Playlist Updated", "Autolist modifiée", "Autolist Updated",
        ]
        var ids: [UUID] = []
        for message in messages.reversed() {
            for receipt in message.receipts.reversed() where titles.contains(receipt.title) {
                if case let .playlist(id)? = receipt.destination, !ids.contains(id) { ids.append(id) }
            }
        }
        return ids.compactMap { id in libraryService.playlists.first { $0.id == id } }
    }

    /// The conversation's playlist a createPlaylist really revises: the one it
    /// names, else one whose name it repeats ("Mix" → "Mix (complet)").
    private func revisedPlaylist(named wanted: String?, newName: String, library: AssistantLibrary) -> Playlist? {
        let made = conversationPlaylists()
        guard !made.isEmpty else { return nil }
        if let wanted, let named = library.playlist(named: wanted), let match = made.first(where: { $0.id == named.id }) {
            return match
        }
        let key = AssistantText.normalize(newName)
        return made.first { playlist in
            let other = AssistantText.normalize(playlist.name)
            return other == key || AssistantText.containsWords(key, other) || AssistantText.containsWords(other, key)
        }
    }

    private func destination(for query: SongQuery?, playlist: String?, library: AssistantLibrary) -> AssistantReceipt.Destination? {
        if let name = playlist ?? query?.playlists?.first, let match = library.playlist(named: name) {
            return .playlist(match.id)
        }
        guard let query else { return nil }
        if query.albums != nil || query.titles != nil || query.nowPlaying == true {
            if let song = library.resolve(query).songs.first {
                return .album(name: song.album, artist: LibraryIndex.artistName(for: song))
            }
        }
        if let artist = query.artists?.first, let name = library.artistNames(matching: artist).first {
            return .artist(name)
        }
        return nil
    }

    private static func title(of destination: AssistantReceipt.Destination) -> String {
        switch destination {
        case let .playlist(id): AppModel.shared.libraryService.playlists.first { $0.id == id }?.name ?? ""
        case let .artist(name): name
        case let .album(name, artist): "\(name) · \(artist)"
        }
    }

    private static func control(_ symbol: String, _ title: String) -> AssistantReceipt {
        AssistantReceipt(symbol: symbol, title: title, detail: "")
    }

    /// Nil when the reply agrees with what was done; otherwise what was done.
    private static func factualReply(_ reply: String, receipts: [AssistantReceipt], songs: [Song], library: [Song]) -> String? {
        let done = receipts.filter { !$0.isFailure && !$0.awaitsConfirmation }
        guard !songs.isEmpty, let main = done.first(where: { !$0.songIDs.isEmpty }) else { return nil }
        let text = AssistantText.normalize(reply)
        var counts: [String: Int] = [:]
        for song in songs { counts[song.artist, default: 0] += 1 }
        let acted = Set(songs.flatMap { [AssistantText.normalize($0.artist), AssistantText.normalize($0.albumArtist ?? "")] })
        // Artists of the library the reply names, none of whose songs are in.
        let named = Set(library.map { AssistantText.normalize($0.artist) }).filter { $0.count >= 4 && AssistantText.containsWords(text, $0) }
        let strays = named.filter { name in !acted.contains { $0 == name || AssistantText.containsWords($0, name) } }
        // A number of songs that isn't the one done (one action on songs).
        var wrongCount = false
        if done.filter({ !$0.songIDs.isEmpty }).count == 1,
           let regex = try? NSRegularExpression(pattern: #"\b(\d+)\s+(titres?|sons?|morceaux|chansons?|songs?|tracks?)\b"#) {
            let range = NSRange(text.startIndex..., in: text)
            wrongCount = regex.matches(in: text, range: range).contains { match in
                Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }.map { $0 != songs.count } ?? false
            }
        }
        guard !strays.isEmpty || wrongCount else { return nil }
        let french = prefersFrench
        let artists = counts.sorted { $0.value > $1.value }.map(\.key)
        let and = french ? " et " : " and "
        var who = artists.prefix(3).joined(separator: ", ")
        if artists.count == 2 { who = artists.joined(separator: and) }
        if artists.count == 3 { who = artists[0] + ", " + artists[1] + and + artists[2] }
        if artists.count > 3 { who += french ? " et d'autres" : " and more" }
        let subject = songs.count == 1 ? "\(songs[0].title) — \(songs[0].artist)" : "\(count(songs.count))" + (french ? " de " : " by ") + who
        guard main.destination != nil, let name = main.detail.components(separatedBy: " · ").first, !name.isEmpty else {
            return "\(main.title)\(french ? " : " : ": ")\(subject)."
        }
        return french ? "\(main.title) : « \(name) », \(subject)." : "\(main.title): “\(name)”, \(subject)."
    }

    private static func unchosenSongs() -> AssistantReceipt {
        AssistantReceipt(
            symbol: "questionmark.circle",
            title: prefersFrench ? "Aucun titre choisi" : "No Songs Chosen",
            detail: prefersFrench ? "Je n'ai pas su quels titres y mettre : rien n'a été créé." : "I couldn't tell which songs to put in it: nothing was created.",
            isFailure: true
        )
    }

    private static func missingPlaylist(_ name: String?) -> AssistantReceipt {
        AssistantReceipt(
            symbol: "questionmark.circle",
            title: prefersFrench ? "Playlist introuvable" : "Playlist not found",
            detail: name.map { prefersFrench ? "Aucune playlist « \($0) »." : "No playlist called “\($0)”." } ?? "",
            isFailure: true
        )
    }

    private static func count(_ songs: Int) -> String {
        prefersFrench ? "\(songs) titre\(songs == 1 ? "" : "s")" : "\(songs) song\(songs == 1 ? "" : "s")"
    }

    /// "“One More Time” — Daft Punk" for one song, else "24 songs · Daft Punk, Justice".
    private static func songsDetail(_ songs: [Song], _ queries: [SongQuery], missing: [String]) -> String {
        var detail: String
        if songs.count == 1, let song = songs.first {
            detail = "\(song.title) — \(song.artist)"
        } else {
            detail = count(songs.count)
            let summary = queries.map(\.summary).filter { !$0.isEmpty }.joined(separator: " + ")
            if !summary.isEmpty { detail += " · " + summary }
        }
        if !missing.isEmpty {
            detail += prefersFrench ? " (introuvable : \(missing.joined(separator: ", ")))" : " (not found: \(missing.joined(separator: ", ")))"
        }
        return detail
    }

    // MARK: Sleep timer

    private func startSleepTimer(minutes: Int) {
        stopSleepTimer()
        if minutes > 0 {
            let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
            sleepTimerEnd = end
            sleepTask = Task { [weak self] in
                try? await Task.sleep(until: .now + .seconds(minutes * 60))
                guard !Task.isCancelled, let self else { return }
                self.player.pause()
                self.sleepTimerEnd = nil
            }
        } else {
            stopsAtEndOfSong = true
            let songID = player.currentSong?.id
            sleepTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let self else { return }
                    if self.player.currentSong?.id != songID || !self.player.isPlaying && self.player.currentTime == 0 {
                        self.player.pause()
                        self.player.seek(to: 0)
                        self.stopsAtEndOfSong = false
                        return
                    }
                }
            }
        }
    }

    private func stopSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimerEnd = nil
        stopsAtEndOfSong = false
    }
}

private extension String {
    var nonEmptyString: String? { isEmpty ? nil : self }
}

// MARK: - Memory

/// What the user asked the assistant to remember, kept on the device and
/// sent with every question.
@MainActor
final class AssistantMemory: ObservableObject {
    static let shared = AssistantMemory()

    struct Item: Identifiable, Codable, Equatable {
        var id = UUID()
        var text: String
        var date = Date()
    }

    @Published private(set) var items: [Item] = []

    private static let fileURL: URL = {
        let folder = URL.applicationSupportDirectory.appending(path: "Assistant", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "memories.json")
    }()

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([Item].self, from: data) {
            items = saved
        }
    }

    func add(_ text: String) {
        // Saying it again moves it up rather than keeping it twice.
        let key = AssistantText.normalize(text)
        items.removeAll { AssistantText.normalize($0.text) == key }
        items.append(Item(text: text))
        save()
    }

    func remove(_ item: Item) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func remove(atOffsets offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        save()
    }

    func removeAll() {
        items = []
        save()
    }

    /// The remembered thing `wanted` names, by its words or a close spelling.
    func item(matching wanted: String) -> Item? {
        let key = AssistantText.normalize(wanted)
        guard !key.isEmpty else { return nil }
        if let exact = items.last(where: { AssistantText.normalize($0.text) == key }) { return exact }
        let keys = Set(AssistantText.match(wanted, in: items.map { AssistantText.normalize($0.text) }))
        if let found = items.last(where: { keys.contains(AssistantText.normalize($0.text)) }) { return found }
        // Most words in common.
        let words = Set(key.split(separator: " ").filter { $0.count > 2 })
        let scored = items.map { item in (item, Set(AssistantText.normalize(item.text).split(separator: " ")).intersection(words).count) }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= max(1, words.count / 2) else { return nil }
        return best.0
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: Self.fileURL, options: .atomic)
        }
    }

    /// iCloud Sync: the memories as another device left them.
    func replaceItems(_ synced: [Item]) {
        guard synced != items else { return }
        items = synced
        save()
    }

    /// "Retiens que je préfère les lives" → remember "je préfère les lives";
    /// "oublie que…" → forget. Nil when the message asks for neither.
    nonisolated static func request(in message: String) -> (text: String, forgets: Bool)? {
        let polite = #"(?:(?:est[- ]ce que )?(?:tu peux|peux[- ]tu|can you|could you|please|stp|s'il te pla[iî]t)[ ,]*)?"#
        let bare = #"\b(?:retiens(?: bien)?|souviens[- ]toi(?: bien)?|rappelle[- ]toi|m[ée]morise|remember)"#
        let remember = #"\b(?:ret(?:iens|enir)(?: bien)?|(?:te )?souvenir|souviens[- ]toi(?: bien)?(?: de)?|rappelle[- ]toi|n['’]oublie pas|garde (?:[çc]a |bien )?en (?:m[ée]moire|t[eê]te)|m[ée]morise|note(?: bien)?|remember|keep in mind|don['’]t forget)"#
        let forget = #"\b(?:oublie|forget)"#
        let tail = #"(?:\s+que|\s+qu['’]|\s+that|\s*:)\s*(.+)$"#
        let options: NSRegularExpression.Options = [.caseInsensitive, .dotMatchesLineSeparators]
        let range = NSRange(message.startIndex..., in: message)
        for (pattern, forgets) in [(polite + forget + tail, true), (polite + remember + tail, false), (#"^\s*"# + polite + bare + #"\s+(.+)$"#, false)] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options),
                  let match = regex.firstMatch(in: message, range: range),
                  let found = Range(match.range(at: 1), in: message) else { continue }
            var text = message[found].trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            guard text.count >= 3 else { continue }
            text = text.prefix(1).uppercased() + text.dropFirst()
            return (text, forgets)
        }
        return nil
    }
}

// MARK: - About the song playing

/// Questions about the song playing, asked from the player. Apart from the
/// Assistant's conversation: no actions, no library, just this song (its
/// details and lyrics), and forgotten when the song changes.
@MainActor
final class SongChat: ObservableObject {
    static let shared = SongChat()

    struct Turn: Identifiable {
        let id = UUID()
        let question: String
        /// Written as it comes, then drawn whole.
        let reply: AssistantLiveReply
        var failed = false
    }

    @Published private(set) var songID: UUID?
    @Published private(set) var turns: [Turn] = []
    @Published private(set) var isWorking = false
    private var task: Task<Void, Never>?

    private init() {}

    /// Whether a model can answer at all.
    var canAnswer: Bool { !AssistantEngines.available().isEmpty }

    /// A new song: a new conversation.
    func follow(_ song: Song) {
        guard songID != song.id else { return }
        cancel()
        songID = song.id
        turns = []
    }

    func cancel() {
        task?.cancel()
        task = nil
        isWorking = false
    }

    /// A clean slate for the same song.
    func clear() {
        cancel()
        turns = []
    }

    func ask(_ text: String, about song: Song, at time: TimeInterval?) {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isWorking else { return }
        follow(song)
        let earlier = turns.filter { !$0.failed && !$0.reply.text.isEmpty }.suffix(3).map {
            AssistantTurn(user: $0.question, assistant: $0.reply.text)
        }
        let turn = Turn(question: question, reply: AssistantLiveReply(questionID: UUID()))
        withAnimation(.smooth(duration: 0.35)) { turns.append(turn) }
        isWorking = true
        let french = AssistantLanguage.of(question, earlier: earlier.map(\.user)) == .french
        // "What model are you": answered by the app. Told to the model, it
        // said it unasked.
        if let engine = AssistantEngines.available().first?.kind, Self.asksAboutItself(question) {
            turn.reply.finish(with: Self.selfIntroduction(engine: engine, french: french))
            isWorking = false
            return
        }
        let details = Self.details(of: song, at: time)
        let lyrics = Self.lyrics(of: song, at: time)
        task = Task { [weak self] in
            let reply = turn.reply
            var text: String?
            for engine in AssistantEngines.available() {
                guard !Task.isCancelled else { break }
                do {
                    text = try await Self.answer(question, earlier: earlier, details: details, lyrics: lyrics,
                                                 french: french, engine: engine.kind) { reply.update($0) }
                    if let text, !text.isEmpty { break }
                } catch {
                    if Task.isCancelled { break }
                }
            }
            guard let self else { return }
            if let text, !text.isEmpty {
                reply.finish(with: text)
            } else if !reply.text.isEmpty {
                // Stopped midway: what was written stays.
                reply.finish(with: reply.text)
            } else if !Task.isCancelled {
                reply.finish(with: french
                    ? "Je n’ai pas pu répondre. Réessaie dans un moment."
                    : "I couldn’t answer that. Try again in a moment.")
                if let index = turns.firstIndex(where: { $0.id == turn.id }) { turns[index].failed = true }
            }
            isWorking = false
            task = nil
        }
    }

    // MARK: Asking

    static func asksNowPlaying(_ question: String) -> Bool {
        let text = AssistantText.normalize(question)
        return text.range(of: #"\b(what|which)( song| track| music)?( is| s|s)? (playing|on)\b|what (song|track|music) (am i|i am|im|i m) (playing|listening)|what am i (listening|playing)|^(c ?est quoi|cest qui|what s|whats|what is|who is|quel est) (ce|cette|le|this|the) (son|morceau|musique|titre|chanson|song|track)( en cours)?$|(quel|quoi|c est quoi|qu est ce que)( le| la| ce)? (son|morceau|musique|titre|chanson)?.*(j ecoute|joue|passe|en cours|qui tourne)|j ecoute quoi|qu est ce que j ecoute"#, options: .regularExpression) != nil
    }

    private static func asksAboutItself(_ question: String) -> Bool {
        let text = AssistantText.normalize(question)
        return text.range(of: #"\b(what|which) (ai |language )?model|who (are|r) (you|u)|what are you\b|are you (chatgpt|gpt|siri|apple|groq|an ai)|(quel|quelle) (modele|ia)|t es qui|tu es qui|qui es tu|c est quoi (ton|comme) (modele|ia)|t es quoi\b|tu es quoi\b"#, options: .regularExpression) != nil
    }

    private static func selfIntroduction(engine: AssistantEngineKind, french: Bool) -> String {
        switch engine {
        case .onDevice:
            french ? "Je suis l’Assistant de VibePod, avec Apple Intelligence, directement sur ton appareil."
                : "I’m VibePod’s Assistant, running on Apple Intelligence, right on your device."
        case .privateCloud:
            french ? "Je suis l’Assistant de VibePod, avec Apple Intelligence sur le Private Cloud Compute d’Apple."
                : "I’m VibePod’s Assistant, running on Apple Intelligence with Apple’s Private Cloud Compute."
        case .mistral:
            french ? "Je suis l’Assistant de VibePod, avec un modèle de Groq."
                : "I’m VibePod’s Assistant, running on a Groq model."
        }
    }

    private static func instructions(french: Bool) -> String {
        """
        You are the music assistant of VibePod, a music player, shown over its player. The user is listening to the song described in SONG and asks you about it: its meaning, its lyrics, a line, its story, its artist.
        Answer in \(french ? "French, using \"tu\"" : "English"), in one to four short sentences, like a friend who knows music. No headings, no lists unless asked, no preamble.
        SONG is true: the artist named there wrote and performs the song, the album and year are where and when it came out. Use them freely.
        Answer only what was asked. Don't add what you don't know. If the user asks something SONG doesn't cover and you aren't sure, say so in a few words. Never make up facts, dates or names.
        You have the song's full lyrics in LYRICS. When the user asks for the lyrics, a part of them or a translation, give exactly that, line by line, taken from LYRICS, even if it's long. Otherwise quote at most one line. You can't play, pause or change songs here.
        """
    }

    private static func prompt(_ question: String, earlier: [AssistantTurn], details: String, lyrics: String?, french: Bool) -> String {
        var parts = ["SONG\n" + details]
        if let lyrics { parts.append("LYRICS\n" + lyrics) }
        if !earlier.isEmpty {
            parts.append("EARLIER\n" + earlier.map { "User: \($0.user)\nYou: \($0.assistant)" }.joined(separator: "\n"))
        }
        parts.append("QUESTION (answer in \(french ? "French" : "English"))\n" + question)
        return parts.joined(separator: "\n\n")
    }

    private static func answer(
        _ question: String, earlier: [AssistantTurn], details: String, lyrics: String?, french: Bool,
        engine: AssistantEngineKind, onText: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> String {
        switch engine {
        case .privateCloud:
            if #available(iOS 27.0, *) {
                let request = prompt(question, earlier: earlier, details: details, lyrics: lyrics.map { String($0.prefix(8000)) }, french: french)
                return try await stream(request, session: LanguageModelSession(model: PrivateCloudComputeLanguageModel(), instructions: instructions(french: french)), onText: onText)
            }
            throw MistralError.modelUnavailable
        case .onDevice:
            // 4k-token models: the lyrics, cut to leave room for the answer.
            let limit = SystemLanguageModel.default.contextSize >= 8000 ? 6000 : 2200
            let request = prompt(question, earlier: earlier, details: details, lyrics: lyrics.map { String($0.prefix(limit)) }, french: french)
            do {
                return try await stream(request, session: LanguageModelSession(instructions: instructions(french: french)), onText: onText)
            } catch where OnDeviceEngine.isGuardrail(error) {
                // Crude lyrics set the guardrails off: the model only talks about them.
                let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
                return try await stream(request, session: LanguageModelSession(model: model, instructions: instructions(french: french)), onText: onText)
            }
        case .mistral:
            guard let key = AIFeatures.apiKey else { throw MistralError.invalidKey }
            let request = prompt(question, earlier: earlier, details: details, lyrics: lyrics.map { String($0.prefix(6000)) }, french: french)
            let text = try await groq(request, system: instructions(french: french), key: key)
            await onText(text)
            return text
        }
    }

    private static func stream(_ request: String, session: LanguageModelSession, onText: @escaping @MainActor @Sendable (String) -> Void) async throws -> String {
        var reply = ""
        for try await snapshot in session.streamResponse(to: request, options: GenerationOptions(temperature: 0.5, maximumResponseTokens: 1500)) {
            reply = String(snapshot.content.drop { $0.isWhitespace })
            await onText(reply)
        }
        return reply
    }

    private static func groq(_ request: String, system: String, key: String) async throws -> String {
        var lastError: Error = MistralError.modelUnavailable
        for model in MistralModelMemory.usable(AIProvider.current.strongModels) {
            var body: [String: Any] = [
                "model": model,
                "temperature": 0.6,
                "max_tokens": 1500,
                "messages": [["role": "system", "content": system], ["role": "user", "content": request]]
            ]
            body.merge(AIProvider.extras(for: model)) { $1 }
            var urlRequest = URLRequest(url: MistralClient.chatURL)
            urlRequest.httpMethod = "POST"
            urlRequest.timeoutInterval = 60
            urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
            do {
                let data = try await MistralClient.send(urlRequest, retryingOnce: true).0
                struct Response: Decodable {
                    struct Choice: Decodable { struct Message: Decodable { let content: String? }; let message: Message }
                    let choices: [Choice]
                }
                let content = try JSONDecoder().decode(Response.self, from: data).choices.first?.message.content ?? ""
                return content.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch MistralError.modelUnavailable {
                MistralModelMemory.skip(model)
                lastError = MistralError.modelUnavailable
            }
        }
        throw lastError
    }

    // MARK: What the model is given

    private static func details(of song: Song, at time: TimeInterval?) -> String {
        // A sentence rather than fields: the small model takes it in better.
        var intro = "This song is “\(song.title)” by \(song.artist)"
        if !song.album.isEmpty { intro += ", from the album \(song.album)" }
        if song.year > 0 { intro += song.album.isEmpty ? ", released in \(song.year)" : " (\(song.year))" }
        var lines = [intro + "."]
        if !song.genre.isEmpty { lines.append("Genre: \(song.genre)") }
        if song.duration > 0 {
            lines.append("Length: \(Int(song.duration) / 60):\(String(format: "%02d", Int(song.duration) % 60))")
        }
        if !StatsExcludedSongs.contains(song.id), song.playCount > 0 { lines.append("The user played it \(song.playCount) times.") }
        if let summary = LyricsSummaries.shared.summary(for: song.id) {
            lines.append("What the lyrics are about: \(LyricsSummaries.plain(summary))")
        }
        return lines.joined(separator: "\n")
    }

    /// The lyrics, the line playing marked ("this line", "what he just said").
    private static func lyrics(of song: Song, at time: TimeInterval?) -> String? {
        guard let lyrics = MusicPlayerService.lyrics(for: song) else { return nil }
        if lyrics.hasTimedLyrics {
            let current = time.flatMap { now in lyrics.lines.lastIndex { $0.time <= now } }
            let text = lyrics.lines.enumerated().map { index, line in
                index == current ? "▶ \(line.text)   ← playing now" : line.text
            }.joined(separator: "\n")
            return text.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        return lyrics.plainText.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// The line playing, for the "what does this mean" suggestion.
    static func currentLine(of song: Song, at time: TimeInterval) -> String? {
        guard let lyrics = MusicPlayerService.lyrics(for: song), lyrics.hasTimedLyrics,
              let line = lyrics.lines.last(where: { $0.time <= time }) else { return nil }
        let text = line.text.trimmingCharacters(in: .whitespaces)
        return text.count >= 6 ? text : nil
    }
}
