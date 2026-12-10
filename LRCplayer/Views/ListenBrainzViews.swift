import SwiftUI

// MARK: - Routes

enum ListenBrainzRoute: Hashable {
    /// An artist, album or song, with your plays from where it was ranked.
    case entity(ListenBrainzEntity, source: ListenBrainzSource, range: ListenBrainzRange)
    /// Another listener, next to you.
    case user(String, similarity: Double?)
}

struct ListenBrainzPage: View {
    let route: ListenBrainzRoute

    var body: some View {
        Group {
            switch route {
            case let .entity(entity, source, range):
                ListenBrainzEntityPage(entity: entity, source: source, range: range)
            case let .user(name, similarity):
                ListenBrainzUserPage(name: name, similarity: similarity)
            }
        }
        .tint(Color.statsTint)
    }
}

// MARK: - Settings card

/// Settings › Extras: connecting a ListenBrainz account, optional. Opening
/// an artist, album or song from Stats needs none.
struct ListenBrainzIntegrationCard: View {
    @State private var service = ListenBrainzService.shared
    @State private var open = false
    @State private var connects = false
    @State private var confirmsDisconnect = false
    @State private var listenCount: Int?

    var body: some View {
        CollapsibleGlassCard(title: "ListenBrainz Integration", systemImage: "globe.europe.africa.fill", expanded: $open) {
            VStack(alignment: .leading, spacing: 14) {
                if let user = service.userName {
                    profile(user)
                    Divider()
                    sync
                } else {
                    Text("Optional: to share your plays and bring in your ListenBrainz history. In Stats, opening an artist, an album or a song shows how it does around the world, with or without an account.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Connect Account") {
                        guard SettingsSwipe.allowsTaps else { return }
                        connects = true
                    }
                    .buttonStyle(.glassProminent)
                }
            }
        }
        .featureTint(FeatureTint.listenBrainz)
        .task(id: service.userName) {
            guard let user = service.userName else { listenCount = nil; return }
            listenCount = (try? await service.listenCount(of: user)) ?? nil
        }
        .sheet(isPresented: $connects) {
            ListenBrainzConnectSheet()
        }
        .alert("Disconnect ListenBrainz?", isPresented: $confirmsDisconnect) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) {
                withAnimation(.smooth) { service.disconnect() }
            }
        } message: {
            Text("Nothing more is sent or brought in. Plays already brought in stay in your stats; you can delete them in Import Listening History.")
        }
    }

    private func profile(_ user: String) -> some View {
        HStack(spacing: 12) {
            ListenBrainzUserAvatar(name: user, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(user)
                    .font(.headline)
                    .lineLimit(1)
                Group {
                    if let listenCount {
                        Text("\(listenCount) plays on ListenBrainz")
                    } else {
                        Text("ListenBrainz")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
            }
            Spacer(minLength: 8)
            Link(destination: ListenBrainzFeature.profile(user)) {
                Image(systemName: "arrow.up.right")
                    .font(.headline)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Open Profile")
        }
    }

    private var sync: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Send My Plays", isOn: Binding(get: { service.sendsListens }, set: { service.setSendsListens($0) }))
                Text(sendStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.numericText())
                if service.sendsListens, service.pastCount > 0 {
                    Button("Send \(service.pastCount) Earlier Plays") {
                        guard SettingsSwipe.allowsTaps else { return }
                        service.sendPastListens()
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .padding(.top, 2)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Bring In My Plays", isOn: Binding(get: { service.importsListens }, set: { service.setImportsListens($0) }))
                Text(importStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.numericText())
            }
            if let problem = service.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Button("Sync Now") {
                    guard SettingsSwipe.allowsTaps else { return }
                    service.scheduleSend(after: 0)
                    Task { await service.pull(force: true) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .disabled(service.isPulling || service.isSending || !(service.sendsListens || service.importsListens))
                Spacer()
                Button("Disconnect", role: .destructive) {
                    guard SettingsSwipe.allowsTaps else { return }
                    confirmsDisconnect = true
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
            }
        }
    }

    private var sendStatus: String {
        guard service.sendsListens else {
            return String(localized: "Your profile on ListenBrainz is public: what you play in VibePod would show there.")
        }
        if service.isSending { return String(localized: "Sending…") }
        let pending = service.pendingCount
        if pending > 0 { return String(localized: "\(pending) plays waiting to be sent.") }
        if let last = service.lastSent {
            return String(localized: "Up to date. Last sent \(last.formatted(.relative(presentation: .named))).")
        }
        return String(localized: "What you play from now on shows on your public profile.")
    }

    private var importStatus: String {
        guard service.importsListens else {
            return String(localized: "Your ListenBrainz plays join your stats, like an imported history. Plays sent from VibePod aren’t counted twice.")
        }
        if service.isPulling {
            return String(localized: "Bringing in your plays… \(service.pulledCount) read.")
        }
        if let last = service.lastPull {
            return String(localized: "Up to date. Checked \(last.formatted(.relative(presentation: .named))).")
        }
        return String(localized: "Your ListenBrainz plays join your stats, like an imported history.")
    }
}

private func lbExpansion(_ binding: Binding<Bool>, count: Int) -> Binding<Bool>? {
    count > StatsList.collapsedCount ? binding : nil
}

extension ListenBrainzEntity {
    /// The same, its plays to be counted again (opened from someone else's
    /// ranking).
    func withCount(_ count: Int) -> ListenBrainzEntity {
        var copy = self
        copy.count = count
        return copy
    }
}

// MARK: - Connecting

struct ListenBrainzConnectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var sends = true
    @State private var imports = true
    @State private var isConnecting = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("User Token", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .fontDesign(token.isEmpty ? nil : .monospaced)
                            .privacySensitive()
                            .focused($focused)
                            .submitLabel(.go)
                            .onSubmit(connect)
                        PasteButton(payloadType: String.self) { strings in
                            token = strings.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? token
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.circle)
                    }
                } header: {
                    Text("Your Account")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        if let failure {
                            Text(failure).foregroundStyle(.red)
                        }
                        Text("Your user token is in your ListenBrainz settings. It’s kept on this device only.")
                        Link("Open ListenBrainz Settings", destination: ListenBrainzFeature.tokenPage)
                            .font(.footnote.weight(.semibold))
                    }
                }

                Section {
                    Toggle("Send My Plays", isOn: $sends)
                    Toggle("Bring In My Plays", isOn: $imports)
                } footer: {
                    Text("Plays sent show on your profile, which anyone can see. You can turn either off later, in Settings › Exclusive Features.")
                }
            }
            .navigationTitle("ListenBrainz")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isConnecting {
                        ProgressView()
                    } else {
                        Button("Connect", systemImage: "checkmark", action: connect)
                            .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .tint(Color.statsTint)
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
    }

    private func connect() {
        guard !isConnecting, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isConnecting = true
        failure = nil
        Task {
            do {
                try await ListenBrainzService.shared.connect(token: token, sends: sends, imports: imports)
                dismiss()
            } catch {
                withAnimation(.smooth) {
                    failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
            isConnecting = false
        }
    }
}

// MARK: - Artist, album, song

private struct ListenBrainzEntityPage: View {
    let entity: ListenBrainzEntity
    let source: ListenBrainzSource
    @State private var model: ListenBrainzEntityModel
    @State private var showsAllListeners = false
    @State private var showsAllSongs = false
    @State private var showsAllAlbums = false
    @EnvironmentObject private var libraryVM: LibraryViewModel

    init(entity: ListenBrainzEntity, source: ListenBrainzSource, range: ListenBrainzRange) {
        self.entity = entity
        self.source = source
        _model = State(initialValue: ListenBrainzEntityModel(entity: entity, source: source, range: range))
    }

    var body: some View {
        ListenBrainzScroll {
            ListenBrainzHero(title: entity.name, subtitle: entity.kind == .artist ? nil : entity.artist) {
                ListenBrainzArtwork(entity: entity, size: 180)
            }

            GlassSegmentedPicker("Period", options: ListenBrainzRange.allCases, selection: Binding(get: { model.range }, set: { model.select($0) }), title: \.label)

            yourPlays

            switch model.phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            case .notFound:
                StatsCard("Not on ListenBrainz", systemImage: "questionmark.circle") {
                    Text(entity.kind == .artist
                         ? String(localized: "This artist wasn’t found on MusicBrainz, the database ListenBrainz relies on.")
                         : String(localized: "This wasn’t found among the artist’s music on ListenBrainz."))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case let .failed(message):
                StatsCard("Unavailable", systemImage: "wifi.exclamationmark") {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(message)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Try Again") { Task { await model.load() } }
                            .buttonStyle(.glass)
                    }
                }
            case .ready:
                content
            }

            links
        }
        .task { await model.load() }
    }

    // MARK: Yours

    /// Only once you've played it.
    @ViewBuilder
    private var yourPlays: some View {
        let allTime = model.yourAllTime
        let range = model.range
        if (allTime ?? 0) > 0 || entity.count > 0 {
        StatsCard("Your Plays", systemImage: "person.fill", accessory: source == .listenBrainz ? "ListenBrainz" : "VibePod") {
            Grid(horizontalSpacing: 12) {
                GridRow {
                    if range != .allTime {
                        StatFigure(value: model.yourPeriod.map { $0.formatted() } ?? "–", label: range.periodLabel)
                    }
                    StatFigure(value: allTime.map { $0.formatted() } ?? "–", label: "All Time")
                    if let share = model.share {
                        StatFigure(value: ListenBrainzFormat.share(share), label: "Of All Plays")
                    }
                }
            }
        }
        .transition(.opacity)
        }
    }

    // MARK: Everyone's

    @ViewBuilder
    private var content: some View {
        if let standing = model.standing {
            ListenBrainzStandingCard(standing: standing, name: entity.kind == .artist ? entity.name : nil, source: source)
        }

        if let totals = model.totals {
            StatsCard("Worldwide", systemImage: "globe.europe.africa.fill", accessory: model.totalsAreAllTime && model.range != .allTime ? ListenBrainzRange.allTime.label : "ListenBrainz") {
                VStack(alignment: .leading, spacing: 16) {
                    Grid(horizontalSpacing: 12) {
                        GridRow {
                            StatFigure(value: ListenBrainzFormat.compact(totals.listens), label: "Plays")
                            StatFigure(value: ListenBrainzFormat.compact(totals.listeners), label: "Listeners")
                            if totals.listeners > 0 {
                                StatFigure(value: ListenBrainzFormat.compact(totals.listens / max(totals.listeners, 1)), label: "Plays Each")
                            }
                        }
                    }
                    if entity.kind == .artist, !ListenBrainzService.shared.isConnected {
                        Divider()
                        Text("Connect your ListenBrainz account to also see the artist’s popular songs and albums.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let place = model.place {
                        Divider()
                        Label {
                            Text(place)
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "list.number")
                                .foregroundStyle(.tint)
                        }
                    }
                }
            }
        }

        if let audience = model.audience, !audience.top.isEmpty {
            StatsCard("Top Listeners", systemImage: "trophy.fill", isExpanded: lbExpansion($showsAllListeners, count: audience.top.count)) {
                VStack(spacing: 0) {
                    RankedList(items: audience.top, isExpanded: showsAllListeners) { rank, listener in
                        RouteLink(.listenBrainz(.user(listener.name, similarity: nil))) {
                            listenerRow(rank: rank, listener: listener)
                        }
                    }
                    if let you = model.outsideYou {
                        Divider().padding(.leading, 90)
                        RankedRow(rank: 0, title: String(localized: "You"), detail: model.outsideGap.map { String(localized: "\($0) more to make the top \(audience.top.count)") } ?? "", trailing: ListenBrainzFormat.compact(you)) {
                            ListenBrainzUserAvatar(name: ListenBrainzService.shared.userName ?? "?", size: 44)
                        }
                        .fontWeight(.semibold)
                        .padding(.vertical, 8)
                    }
                }
            }
        }

        if !model.artistSongs.isEmpty, entity.kind == .artist {
            StatsCard("Popular Songs", systemImage: "music.note", isExpanded: lbExpansion($showsAllSongs, count: model.artistSongs.count)) {
                RankedList(items: model.artistSongs, isExpanded: showsAllSongs) { rank, item in
                    RouteLink(.listenBrainz(.entity(model.child(.song, item), source: source, range: model.range))) {
                        RankedRow(rank: rank, title: item.name, detail: StatsFormat.listeners(item.listeners), trailing: ListenBrainzFormat.compact(item.listens)) {
                            ListenBrainzArtwork(entity: model.child(.song, item), size: 44)
                        }
                    }
                }
            }
        }

        if !model.artistAlbums.isEmpty, entity.kind == .artist {
            StatsCard("Popular Albums", systemImage: "square.stack.fill", isExpanded: lbExpansion($showsAllAlbums, count: model.artistAlbums.count)) {
                RankedList(items: model.artistAlbums, isExpanded: showsAllAlbums) { rank, item in
                    RouteLink(.listenBrainz(.entity(model.child(.album, item), source: source, range: model.range))) {
                        RankedRow(rank: rank, title: item.name, detail: StatsFormat.listeners(item.listeners), trailing: ListenBrainzFormat.compact(item.listens)) {
                            ListenBrainzArtwork(entity: model.child(.album, item), size: 44)
                        }
                    }
                }
            }
        }
    }

    private func listenerRow(rank: Int, listener: ListenBrainzListener) -> some View {
        let isYou = ListenBrainzService.shared.userName.map { $0.caseInsensitiveCompare(listener.name) == .orderedSame } ?? false
        return RankedRow(rank: rank, title: isYou ? String(localized: "You") : listener.name, detail: isYou ? listener.name : "", trailing: ListenBrainzFormat.compact(listener.count)) {
            ListenBrainzUserAvatar(name: listener.name, size: 44)
                .overlay {
                    if isYou {
                        Circle().strokeBorder(Color.statsTint, lineWidth: 2.5)
                    }
                }
        }
        .fontWeight(isYou ? .semibold : nil)
    }

    @ViewBuilder
    private var links: some View {
        let artistInLibrary = entity.kind == .artist ? libraryVM.artist(named: entity.name) : nil
        let page = model.resolvedEntity.flatMap(ListenBrainzFeature.page)
        if artistInLibrary != nil || page != nil {
            VStack(spacing: 0) {
                if let artist = artistInLibrary {
                    RouteLink(.artist(artist.name), showsChevron: true) {
                        Label("Show in Library", systemImage: "music.note.house")
                            .padding(.vertical, 14)
                    }
                    if page != nil { Divider().padding(.leading, 40) }
                }
                if let page {
                    Link(destination: page) {
                        HStack {
                            Label(entity.kind == .song ? "Open in MusicBrainz" : "Open in ListenBrainz", systemImage: "safari")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .foregroundStyle(.primary)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 4)
            .glassEffect(.regular, in: .rect(cornerRadius: 28))
        }
    }
}

/// Where you stand, or where you'd stand, among the biggest listeners.
enum ListenBrainzStanding: Equatable {
    /// You, among them on ListenBrainz.
    case ranked(Int)
    /// Where your plays would put you.
    case wouldRank(Int, plays: Int)
    /// The plays you're missing to get in.
    case outside(gap: Int, top: Int)
}

private struct ListenBrainzStandingCard: View {
    let standing: ListenBrainzStanding
    /// The artist's name; nil for an album.
    let name: String?
    let source: ListenBrainzSource

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(value)
                    .font(.largeTitle.bold())
                    .monospacedDigit()
                Text(caption)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular.tint(Color.statsTint.opacity(0.22)), in: .rect(cornerRadius: 28))
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch standing {
        case .ranked: "trophy.fill"
        case .wouldRank: "medal.fill"
        case .outside: "arrow.up.right"
        }
    }

    private var value: String {
        switch standing {
        case let .ranked(rank), let .wouldRank(rank, _): String(localized: "No. \(rank)")
        case let .outside(gap, _): gap.formatted()
        }
    }

    private var caption: String {
        switch standing {
        case .ranked:
            if let name { return String(localized: "Among \(name)’s listeners on ListenBrainz.") }
            return String(localized: "Among this album’s listeners on ListenBrainz.")
        case let .wouldRank(_, plays):
            let where_ = source == .vibePod ? String(localized: "in VibePod") : String(localized: "on ListenBrainz")
            if let name { return String(localized: "Where your \(plays) plays \(where_) would put you among \(name)’s listeners.") }
            return String(localized: "Where your \(plays) plays \(where_) would put you among this album’s listeners.")
        case let .outside(_, top):
            if let name { return String(localized: "More plays to join the top \(top) of \(name)’s listeners.") }
            return String(localized: "More plays to join the top \(top) of this album’s listeners.")
        }
    }
}

@MainActor @Observable
final class ListenBrainzEntityModel {
    enum Phase: Equatable {
        case loading, ready, notFound
        case failed(String)
    }

    let entity: ListenBrainzEntity
    let source: ListenBrainzSource
    /// The period the figures cover, picked on the page.
    private(set) var range: ListenBrainzRange
    private(set) var phase = Phase.loading
    private(set) var yourAllTime: Int?
    /// Your plays over `range`.
    private(set) var yourPeriod: Int?
    private var periodTask: Task<Void, Never>?
    private(set) var artistMBID: String?
    private(set) var audience: ListenBrainzAudience?
    private(set) var artistSongs: [ListenBrainzGlobalItem] = []
    private(set) var artistAlbums: [ListenBrainzGlobalItem] = []
    /// The album or song among the artist's, by everyone's plays.
    private(set) var match: (item: ListenBrainzGlobalItem, rank: Int, of: Int)?
    /// The album or song found on MusicBrainz instead (without an account,
    /// ListenBrainz doesn't list the artist's).
    private(set) var found: ListenBrainzGlobalItem?

    init(entity: ListenBrainzEntity, source: ListenBrainzSource, range: ListenBrainzRange) {
        self.entity = entity
        self.source = source
        self.range = range
    }

    /// With the IDs found, for its ListenBrainz page.
    var resolvedEntity: ListenBrainzEntity? {
        var resolved = entity
        switch entity.kind {
        case .artist: resolved.mbid = entity.mbid ?? artistMBID
        case .album, .song: resolved.mbid = match?.item.mbid ?? found?.mbid ?? entity.mbid
        }
        return resolved.mbid == nil ? nil : resolved
    }

    /// Songs only have all-time figures on ListenBrainz.
    var totalsAreAllTime: Bool { range == .allTime || entity.kind == .song }

    var totals: (listens: Int, listeners: Int)? {
        if totalsAreAllTime, let item = match?.item ?? found { return (item.listens, item.listeners) }
        if let audience, let listens = audience.totalListens { return (listens, audience.totalListeners ?? 0) }
        return nil
    }

    /// Your plays over the period.
    var yourPlays: Int? { range == .allTime ? yourAllTime : yourPeriod }

    /// Your plays, out of everyone's over the same period.
    var share: Double? {
        guard range == .allTime || entity.kind != .song,
              let totals, totals.listens > 0, let you = yourPlays, you > 0,
              you < totals.listens else { return nil }
        // More than everyone's: your plays aren't in ListenBrainz's count.
        return Double(you) / Double(totals.listens)
    }

    /// "No. 3 of Daft Punk's 1,003 songs."
    var place: String? {
        guard let match else { return nil }
        return entity.kind == .song
            ? String(localized: "No. \(match.rank) of \(entity.artist)’s \(match.of) songs, by plays worldwide.")
            : String(localized: "No. \(match.rank) of \(entity.artist)’s \(match.of) albums, by plays worldwide.")
    }

    var standing: ListenBrainzStanding? {
        guard entity.kind != .song, let top = audience?.top, let last = top.last else { return nil }
        if source == .listenBrainz, let user = ListenBrainzService.shared.userName,
           let index = top.firstIndex(where: { $0.name.caseInsensitiveCompare(user) == .orderedSame }) {
            return .ranked(index + 1)
        }
        guard let you = yourPlays, you > 0 else { return nil }
        let ahead = top.filter { $0.count > you }.count
        if ahead < top.count { return .wouldRank(ahead + 1, plays: you) }
        return .outside(gap: last.count - you + 1, top: top.count)
    }

    /// Your plays, shown below the top listeners when you're not among them.
    var outsideYou: Int? {
        guard case .outside = standing, let you = yourPlays, you > 0 else { return nil }
        return you
    }

    var outsideGap: Int? {
        if case let .outside(gap, _) = standing { return gap }
        return nil
    }

    /// One of the artist's songs or albums, as a page of its own.
    func child(_ kind: ListenBrainzEntity.Kind, _ item: ListenBrainzGlobalItem) -> ListenBrainzEntity {
        ListenBrainzEntity(kind: kind, name: item.name, artist: entity.name, count: 0, mbid: item.mbid, artistMBID: artistMBID, coverMBID: item.coverMBID)
    }

    /// Another period: only the figures that depend on it are fetched again.
    func select(_ newRange: ListenBrainzRange) {
        guard newRange != range else { return }
        range = newRange
        periodTask?.cancel()
        periodTask = Task { [weak self] in await self?.loadPeriod() }
    }

    private func loadPeriod() async {
        let range = range
        async let you = range == .allTime ? nil : yourCount(in: range)
        var audience = self.audience
        if phase == .ready, entity.kind != .song,
           let id = entity.kind == .artist ? artistMBID : (match?.item.mbid ?? entity.mbid ?? found?.mbid) {
            audience = try? await ListenBrainzService.shared.audience(entity.kind, mbid: id, range: range)
        }
        let period = await you
        guard !Task.isCancelled, range == self.range else { return }
        withAnimation(.smooth) {
            if range != .allTime { yourPeriod = period }
            self.audience = audience
        }
    }

    func load() async {
        let service = ListenBrainzService.shared
        if phase != .loading { phase = .loading }
        if yourAllTime == nil {
            async let all = yourCount(in: .allTime)
            async let period = range == .allTime ? nil : yourCount(in: range)
            let found = await (all, period)
            withAnimation(.smooth) {
                yourAllTime = found.0
                yourPeriod = found.1
            }
        }

        var artistID = entity.artistMBID ?? (entity.kind == .artist ? entity.mbid : nil)
        if artistID == nil {
            artistID = await service.artistMBID(named: entity.kind == .artist ? entity.name : entity.artist)
        }
        guard let artistID else {
            withAnimation(.smooth) { phase = .notFound }
            return
        }
        artistMBID = artistID

        do {
            switch entity.kind {
            case .artist:
                // The popular songs and albums come after, if they come: for
                // a big discography ListenBrainz can take too long.
                async let songs = try? service.topSongs(ofArtist: artistID)
                async let albums = try? service.topAlbums(ofArtist: artistID)
                let audience = try await service.audience(.artist, mbid: artistID, range: range)
                withAnimation(.smooth) {
                    self.audience = audience
                    phase = .ready
                }
                let popular = await (songs, albums)
                guard !Task.isCancelled else { return }
                withAnimation(.smooth) {
                    artistSongs = Array((popular.0 ?? []).prefix(StatsList.expandedCount))
                    artistAlbums = Array((popular.1 ?? []).prefix(StatsList.expandedCount))
                }
            case .album:
                let albums = (try? await service.topAlbums(ofArtist: artistID)) ?? []
                let ranked = Self.find(entity, in: albums)
                var found: ListenBrainzGlobalItem?
                if ranked == nil, entity.mbid == nil {
                    found = await service.album(named: entity.name, artistMBID: artistID)
                }
                var audience: ListenBrainzAudience?
                if let id = ranked?.item.mbid ?? entity.mbid ?? found?.mbid {
                    audience = try? await service.audience(.album, mbid: id, range: range)
                }
                let known = ranked != nil || found != nil || audience?.totalListens != nil || audience?.top.isEmpty == false
                withAnimation(.smooth) {
                    match = ranked.map { ($0.item, $0.rank, albums.count) }
                    self.found = found
                    self.audience = audience
                    phase = known ? .ready : .notFound
                }
            case .song:
                let songs = (try? await service.topSongs(ofArtist: artistID)) ?? []
                let ranked = Self.find(entity, in: songs)
                var found: ListenBrainzGlobalItem?
                if ranked == nil {
                    found = await service.song(named: entity.name, artistMBID: artistID, knownID: entity.mbid)
                }
                withAnimation(.smooth) {
                    match = ranked.map { ($0.item, $0.rank, songs.count) }
                    self.found = found
                    phase = ranked == nil && found == nil ? .notFound : .ready
                }
            }
        } catch {
            if error is CancellationError { return }
            withAnimation(.smooth) {
                phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// The same release or recording, else the same title.
    private static func find(_ entity: ListenBrainzEntity, in items: [ListenBrainzGlobalItem]) -> (item: ListenBrainzGlobalItem, rank: Int)? {
        if let id = entity.mbid, let index = items.firstIndex(where: { $0.mbid == id }) {
            return (items[index], index + 1)
        }
        let key = HistoryText.key(entity.name)
        if let index = items.firstIndex(where: { HistoryText.key($0.name) == key }) {
            return (items[index], index + 1)
        }
        let loose = HistoryText.looseTitle(entity.name)
        guard !loose.isEmpty else { return nil }
        if let index = items.firstIndex(where: { HistoryText.looseTitle($0.name) == loose }) {
            return (items[index], index + 1)
        }
        return nil
    }

    /// Your plays of it over the period, from where it was ranked.
    private func yourCount(in range: ListenBrainzRange) async -> Int {
        let service = ListenBrainzService.shared
        guard source == .listenBrainz, let user = service.userName else {
            return service.localCount(of: entity, in: range)
        }
        guard let ranking = try? await service.top(entity.kind, of: user, range: range, count: 1000) else {
            return 0
        }
        let key = HistoryText.key(entity.name)
        let found = ranking.items.first { item in
            if let id = entity.mbid, item.mbid == id { return true }
            return HistoryText.key(item.name) == key && (entity.kind == .artist || HistoryText.key(item.artist) == HistoryText.key(entity.artist))
        }
        return found?.count ?? 0
    }
}

// MARK: - Another listener

private struct ListenBrainzUserPage: View {
    let name: String
    let similarity: Double?
    @State private var model: ListenBrainzUserModel
    @State private var showsAllShared = false
    @State private var showsAllDiscover = false

    init(name: String, similarity: Double?) {
        self.name = name
        self.similarity = similarity
        _model = State(initialValue: ListenBrainzUserModel(name: name))
    }

    var body: some View {
        ListenBrainzScroll {
            ListenBrainzHero(title: name, subtitle: similarity.map(ListenBrainzFormat.similarity)) {
                ListenBrainzUserAvatar(name: name, size: 140)
            }

            if model.isLoading, model.theirs.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            } else if let failure = model.failure, model.theirs.isEmpty {
                StatsCard("Unavailable", systemImage: "wifi.exclamationmark") {
                    Text(failure)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                StatsCard("Overview", systemImage: "square.grid.2x2.fill") {
                    Grid(horizontalSpacing: 12) {
                        GridRow {
                            StatFigure(value: model.listenCount.map(ListenBrainzFormat.compact) ?? "–", label: "Plays")
                            StatFigure(value: model.artistCount.map(ListenBrainzFormat.compact) ?? "–", label: "Artists")
                            StatFigure(value: model.shared.count.formatted(), label: "In Common")
                        }
                    }
                }

                if !model.shared.isEmpty {
                    StatsCard("Artists You Share", systemImage: "person.2.fill", isExpanded: lbExpansion($showsAllShared, count: model.shared.count)) {
                        RankedList(items: model.shared, isExpanded: showsAllShared) { rank, pair in
                            RouteLink(.listenBrainz(.entity(pair.artist.withCount(0), source: model.source, range: .allTime))) {
                                RankedRow(rank: rank, title: pair.artist.name, detail: String(localized: "You \(pair.yours) · \(name) \(pair.theirs)")) {
                                    ListenBrainzArtwork(entity: pair.artist, size: 44)
                                }
                            }
                        }
                    }
                }

                if !model.discover.isEmpty {
                    StatsCard("To Discover", systemImage: "sparkles", isExpanded: lbExpansion($showsAllDiscover, count: model.discover.count)) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Artists \(name) plays a lot that you don’t.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            RankedList(items: model.discover, isExpanded: showsAllDiscover) { rank, artist in
                                RouteLink(.listenBrainz(.entity(artist.withCount(0), source: model.source, range: .allTime))) {
                                    RankedRow(rank: rank, title: artist.name, detail: "", trailing: StatsFormat.plays(artist.count)) {
                                        ListenBrainzArtwork(entity: artist, size: 44)
                                    }
                                }
                            }
                        }
                    }
                }
            }

            Link(destination: ListenBrainzFeature.profile(name)) {
                HStack {
                    Label("Open Profile", systemImage: "safari")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .contentShape(Rectangle())
            }
            .foregroundStyle(.primary)
            .glassEffect(.regular, in: .rect(cornerRadius: 28))
        }
        .task { await model.load() }
    }
}

@MainActor @Observable
final class ListenBrainzUserModel {
    struct SharedArtist: Hashable {
        let artist: ListenBrainzEntity
        let yours: Int
        let theirs: Int
    }

    let name: String
    private(set) var theirs: [ListenBrainzEntity] = []
    private(set) var shared: [SharedArtist] = []
    private(set) var discover: [ListenBrainzEntity] = []
    private(set) var listenCount: Int?
    private(set) var artistCount: Int?
    private(set) var isLoading = false
    private(set) var failure: String?

    /// Yours from the account when connected, else VibePod's.
    var source: ListenBrainzSource {
        ListenBrainzService.shared.isConnected ? .listenBrainz : .vibePod
    }

    init(name: String) {
        self.name = name
    }

    func load() async {
        let service = ListenBrainzService.shared
        isLoading = true
        defer { isLoading = false }
        do {
            async let ranking = service.top(.artist, of: name, range: .allTime, count: 100)
            async let count = service.listenCount(of: name)
            let found = try await ranking
            let total = try? await count
            let mine = await yourArtists()

            let theirs = found?.items ?? []
            var yours: [String: (rank: Int, count: Int)] = [:]
            for (index, artist) in mine.enumerated() {
                yours[HistoryText.key(artist.name)] = (index, artist.count)
            }
            var shared: [(pair: SharedArtist, score: Int)] = []
            var discover: [ListenBrainzEntity] = []
            for (index, artist) in theirs.enumerated() {
                if let own = yours[HistoryText.key(artist.name)] {
                    shared.append((SharedArtist(artist: artist, yours: own.count, theirs: artist.count), index + own.rank))
                } else {
                    discover.append(artist)
                }
            }
            withAnimation(.smooth) {
                self.theirs = theirs
                self.shared = shared.sorted { $0.score < $1.score }.prefix(StatsList.expandedCount).map(\.pair)
                self.discover = Array(discover.prefix(StatsList.expandedCount))
                listenCount = total ?? nil
                artistCount = found?.total
            }
        } catch {
            if error is CancellationError { return }
            failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Your top 100 artists of all time.
    private func yourArtists() async -> [ListenBrainzEntity] {
        let service = ListenBrainzService.shared
        if let user = service.userName, let ranking = try? await service.top(.artist, of: user, range: .allTime, count: 100) {
            return ranking.items
        }
        let stats = ListeningStatsService.shared
        var counts: [String: Int] = [:]
        for entry in stats.allEntries() {
            counts[stats.artist(for: entry), default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }.prefix(100).map {
            ListenBrainzEntity(kind: .artist, name: $0.key, artist: "", count: $0.value)
        }
    }
}

// MARK: - Pieces

private struct ListenBrainzScroll<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                content
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .background(Color(uiColor: .settingsBackground).ignoresSafeArea())
    }
}

private struct ListenBrainzHero<Artwork: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let artwork: Artwork

    var body: some View {
        VStack(spacing: 14) {
            artwork
                .shadow(color: .black.opacity(0.28), radius: 20, y: 12)
            VStack(spacing: 4) {
                Text(title)
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

struct ListenBrainzUserAvatar: View {
    let name: String
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            Circle().fill(Color(hue: ArtistAvatar.monogramHue(for: name), saturation: 0.32, brightness: 0.38))
            Text(ArtistAvatar.monogram(for: name))
                .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The library's artwork when it has the music, else the Cover Art
/// Archive's.
struct ListenBrainzArtwork: View {
    let entity: ListenBrainzEntity
    var size: CGFloat = 44
    @EnvironmentObject private var libraryVM: LibraryViewModel

    var body: some View {
        switch entity.kind {
        case .artist:
            ArtistAvatarView(artistName: libraryArtistName ?? entity.name, songs: libraryArtistName.flatMap { libraryVM.artist(named: $0)?.songs } ?? [], size: size)
        case .album, .song:
            let radius = size * (size > 100 ? 0.06 : 0.14)
            if let song = librarySong {
                ArtworkImage(source: song.artworkSource, cornerRadius: radius, points: size)
                    .frame(width: size, height: size)
            } else {
                ListenBrainzCover(mbid: entity.coverMBID, size: size, cornerRadius: radius, symbol: entity.kind == .album ? "square.stack" : "music.note")
            }
        }
    }

    private var libraryArtistName: String? {
        libraryVM.artist(named: entity.name).map { _ in entity.name }
            ?? ListenBrainzLibrary.shared.artistName(entity.name, in: libraryVM.songs)
    }

    private var librarySong: Song? {
        if let id = entity.songID, let song = libraryVM.songs.first(where: { $0.id == id }) { return song }
        return ListenBrainzLibrary.shared.song(for: entity, in: libraryVM.songs)
    }
}

/// The library looked up by ListenBrainz's names (case and punctuation
/// aside), built once per library.
@MainActor
final class ListenBrainzLibrary {
    static let shared = ListenBrainzLibrary()

    private var signature: [UUID] = []
    private var byTitle: [String: [Song]] = [:]
    private var byAlbum: [String: [Song]] = [:]
    private var artists: [String: String] = [:]

    private func index(_ songs: [Song]) {
        let current = [songs.first?.id, songs.last?.id].compactMap { $0 } + [UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", songs.count)) ?? UUID()]
        guard current != signature else { return }
        signature = current
        byTitle = [:]
        byAlbum = [:]
        artists = [:]
        for song in songs {
            byTitle[HistoryText.key(song.title), default: []].append(song)
            byAlbum[HistoryText.key(song.album), default: []].append(song)
            let name = LibraryIndex.artistName(for: song)
            artists[HistoryText.key(name)] = name
        }
    }

    func artistName(_ name: String, in songs: [Song]) -> String? {
        index(songs)
        return artists[HistoryText.key(name)]
    }

    func song(for entity: ListenBrainzEntity, in songs: [Song]) -> Song? {
        index(songs)
        let candidates = (entity.kind == .album ? byAlbum : byTitle)[HistoryText.key(entity.name)] ?? []
        guard !candidates.isEmpty else { return nil }
        let wanted = HistoryText.artistKeys(entity.artist)
        return candidates.first { song in
            var keys = HistoryText.artistKeys(song.artist)
            if let albumArtist = song.albumArtist { keys.formUnion(HistoryText.artistKeys(albumArtist)) }
            keys.insert(HistoryText.key(LibraryIndex.artistName(for: song)))
            return !keys.isDisjoint(with: wanted)
        }
    }
}

/// A cover from the Cover Art Archive.
struct ListenBrainzCover: View {
    let mbid: String?
    let size: CGFloat
    let cornerRadius: CGFloat
    var symbol = "music.note"
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemFill))
            Image(systemName: symbol)
                .font(.system(size: size * 0.36, weight: .medium))
                .foregroundStyle(.secondary)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: mbid) {
            guard let mbid else { return }
            let loaded = await ListenBrainzCovers.shared.image(mbid, large: size > 100)
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}

@MainActor
final class ListenBrainzCovers {
    static let shared = ListenBrainzCovers()
    private let cache = NSCache<NSString, UIImage>()
    private var missing: Set<String> = []
    private var loading: [String: Task<UIImage?, Never>] = [:]

    func image(_ mbid: String, large: Bool) async -> UIImage? {
        let key = mbid + (large ? "-500" : "-250")
        if let image = cache.object(forKey: key as NSString) { return image }
        if missing.contains(key) { return nil }
        if let task = loading[key] { return await task.value }
        guard let url = URL(string: "https://coverartarchive.org/release/\(mbid)/front-\(large ? 500 : 250)") else { return nil }
        let side: CGFloat = large ? 600 : 150
        let task = Task.detached(priority: .utility) { () -> UIImage? in
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let image = UIImage(data: data) else { return nil }
            return await image.byPreparingThumbnail(ofSize: CGSize(width: side, height: side)) ?? image
        }
        loading[key] = task
        let image = await task.value
        loading[key] = nil
        if let image {
            cache.setObject(image, forKey: key as NSString)
        } else {
            missing.insert(key)
        }
        return image
    }
}


enum ListenBrainzFormat {
    /// "1.2M", "34K", "980".
    static func compact(_ value: Int) -> String {
        value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }

    static func similarity(_ value: Double) -> String {
        String(localized: "\(Int((value * 100).rounded())) % alike")
    }

    static func share(_ value: Double) -> String {
        if value < 0.0001 { return "< 0.01 %".replacingOccurrences(of: ".", with: Locale.current.decimalSeparator ?? ".") }
        return value.formatted(.percent.precision(.significantDigits(1...2)))
    }
}

extension ListenBrainzRange {
    /// The period's plays, in a figure's label.
    var periodLabel: LocalizedStringKey {
        switch self {
        case .week: "This Week"
        case .month: "This Month"
        case .year: "This Year"
        case .allTime: "All Time"
        }
    }

    /// "this week", ending a sentence.
    var periodPhrase: String {
        switch self {
        case .week: String(localized: "this week")
        case .month: String(localized: "this month")
        case .year: String(localized: "this year")
        case .allTime: String(localized: "in all")
        }
    }
}

extension StatsFormat {
    static func listeners(_ value: Int) -> String {
        value == 1 ? String(localized: "1 listener") : String(localized: "\(ListenBrainzFormat.compact(value)) listeners")
    }
}
