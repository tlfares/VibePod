import SwiftUI
import UIKit

// MARK: - Matching

/// A playlist's songs and their Spotify versions, for the share sheet and
/// the review of the matches.
@MainActor
final class ShareMatchSession: ObservableObject, Identifiable {
    let id = UUID()
    let playlistID: UUID
    let songs: [Song]
    @Published private(set) var isMatching = false
    private var isRunning = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    /// Spotify's results for the songs searched in this session.
    private(set) var candidates: [UUID: [SpotifyTrack]] = [:]

    init(playlistID: UUID, songs: [Song]) {
        self.playlistID = playlistID
        var seen = Set<UUID>()
        self.songs = songs.filter { seen.insert($0.id).inserted }
    }

    func run() async {
        guard !isRunning else { return }
        isRunning = true
        let found = await PlaylistShareService.shared.resolveMatches(for: songs) { [weak self] done, total in
            // Only when there are songs to search: matches already known
            // show at once.
            guard let self, total > 0 else { return }
            self.done = done
            self.total = total
            if !self.isMatching { self.isMatching = true }
        }
        candidates.merge(found) { $1 }
        if isMatching { isMatching = false }
        isRunning = false
        // Apple Music IDs come slower (iTunes allows few searches): they go
        // on in the background and reach live pages once found.
        PlaylistShareService.shared.resolveAppleMatches(for: songs)
    }

    func remember(_ results: [SpotifyTrack], for song: Song) {
        candidates[song.id] = results
    }

    var foundCount: Int {
        songs.filter { PlaylistShareService.shared.match(for: $0)?.trackID != nil }.count
    }
}

// MARK: - Share sheet

struct PlaylistShareSheet: View {
    let playlistID: UUID
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @ObservedObject private var service = PlaylistShareService.shared
    @StateObject private var session: ShareMatchSession
    @Environment(\.dismiss) private var dismiss
    @State private var autoUpdate = true
    @State private var address = ""
    @State private var addressState: PlaylistShareService.AddressState = .unknown
    /// The suggested address, already known to be free.
    @State private var suggestedAddress: String?
    /// For this link only: other pages don't pick it up.
    @State private var owner = ""
    @State private var isCreating = false
    @State private var created: SharedPlaylistLink?
    @State private var errorMessage: String?
    @FocusState private var focus: Field?

    private enum Field { case address, owner }

    init(playlist: Playlist, songs: [Song]) {
        playlistID = playlist.id
        _session = StateObject(wrappedValue: ShareMatchSession(playlistID: playlist.id, songs: songs))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let playlist = libraryVM.playlist(withID: playlistID) {
                        header(playlist)
                    }
                    if let created {
                        createdCard(created)
                            .transition(.blurReplace)
                    } else {
                        autoUpdateButton
                            .transition(.blurReplace)
                        linkCard
                            .transition(.blurReplace)
                        matchCard
                            .transition(.blurReplace)
                        createButton
                            .transition(.blurReplace)
                    }
                    let existing = service.links(for: playlistID).filter { $0.id != created?.id }
                    if !existing.isEmpty {
                        existingCard(existing)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
                .animation(.smooth, value: created?.id)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .settingsBackground).ignoresSafeArea())
            .navigationTitle("Share Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
            .task { await session.run() }
            .task { await suggestAddress() }
            .task(id: address) { await checkAddress() }
            .alert("Couldn’t Share", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private func header(_ playlist: Playlist) -> some View {
        HStack(spacing: 14) {
            ArtworkImage(source: libraryVM.playlistArtwork(playlist), cornerRadius: 10, points: 64, placeholderSymbol: "music.note.list")
                .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .font(.headline)
                    .lineLimit(2)
                Text("\(session.songs.count) songs")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }

    // MARK: Form

    private var autoUpdateButton: some View {
        Button {
            autoUpdate.toggle()
        } label: {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Update Automatically")
                        .font(.body.weight(.semibold))
                    Text(autoUpdate ? "The page follows the changes you make to the playlist." : "The page keeps the playlist as it is now.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: autoUpdate ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(autoUpdate ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(16)
            .contentShape(.rect(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .glassEffect(autoUpdate ? .regular.tint(.accentColor.opacity(0.22)).interactive() : .regular.interactive(),
                     in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .animation(.smooth, value: autoUpdate)
        .sensoryFeedback(.selection, trigger: autoUpdate)
        .accessibilityAddTraits(autoUpdate ? .isSelected : [])
    }

    private var linkCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "link")
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                Text("Address")
                Spacer(minLength: 8)
                TextField("Address", text: $address, prompt: Text("Automatic"))
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .focused($focus, equals: .address)
                    .submitLabel(.next)
                    .onSubmit { focus = .owner }
                    .onChange(of: address) { _, value in
                        let cleaned = String(value.lowercased().filter { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }.prefix(40))
                        if cleaned != value { address = cleaned }
                    }
                addressIndicator
            }
            // Always there: the suggested address fills in without moving
            // the sheet as it opens.
            Text(verbatim: "\(PlaylistShareService.server.host() ?? "")/p/\(address.isEmpty ? "…" : address)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            if let hint = addressHint {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(addressState == .taken ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .transition(.opacity)
            }
            Divider()
            HStack(spacing: 12) {
                Image(systemName: "person")
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                TextField("Your Name", text: $owner, prompt: Text("Your name (optional)"))
                    .textContentType(.name)
                    .focused($focus, equals: .owner)
                    .submitLabel(.done)
            }
            Text("Shown on this page only, as “Shared by…”.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .animation(.smooth, value: addressHint == nil)
    }

    @ViewBuilder
    private var addressIndicator: some View {
        Group {
            switch addressState {
            case .checking:
                ProgressView()
                    .controlSize(.small)
            case .available:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .taken:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
            case .invalid:
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
            case .unknown:
                EmptyView()
            }
        }
        .frame(width: 20)
    }

    private var addressHint: LocalizedStringKey? {
        guard !address.isEmpty else { return nil }
        switch addressState {
        case .taken: return "This address is already taken."
        case .invalid: return "3 to 40 lowercase letters, digits or hyphens."
        default: return nil
        }
    }

    /// Fills in the playlist's name as the address, unless the owner
    /// started on one.
    private func suggestAddress() async {
        guard address.isEmpty, let playlist = libraryVM.playlist(withID: playlistID),
              let suggestion = await service.suggestedAddress(for: playlist.name),
              address.isEmpty, focus != .address else { return }
        suggestedAddress = suggestion
        address = suggestion
    }

    private func checkAddress() async {
        guard !address.isEmpty else {
            addressState = .unknown
            return
        }
        if address == suggestedAddress {
            addressState = .available
            return
        }
        guard PlaylistShareService.isValidAddress(address) else {
            // Let the owner finish typing before complaining.
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { addressState = .invalid }
            return
        }
        addressState = .checking
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        let state = await service.checkAddress(address)
        if !Task.isCancelled { addressState = state }
    }

    private var matchCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "waveform")
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Streaming Versions")
                        .font(.headline)
                    Group {
                        if session.isMatching {
                            Text("Searching on Spotify… \(session.done) of \(session.total)")
                        } else {
                            Text("\(session.foundCount) of \(session.songs.count) songs found on Spotify")
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                }
                Spacer(minLength: 0)
            }
            Text("They let visitors play previews and open the songs on Spotify, Apple Music, Deezer or Tidal.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            // The progress runs along the divider: nothing moves for it.
            Divider()
                .opacity(session.isMatching ? 0 : 1)
                .overlay {
                    ProgressView(value: Double(session.done), total: Double(max(session.total, 1)))
                        .opacity(session.isMatching ? 1 : 0)
                }
            NavigationLink {
                ShareMatchReviewView(session: session)
            } label: {
                HStack {
                    Text("Review Matches")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.isMatching)
            .opacity(session.isMatching ? 0.4 : 1)
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .animation(.smooth, value: session.done)
    }

    private var canCreate: Bool {
        guard !session.isMatching, !isCreating else { return false }
        if address.isEmpty { return true }
        return addressState == .available || addressState == .unknown
    }

    private var createButton: some View {
        Button(action: create) {
            Group {
                if isCreating {
                    ProgressView()
                } else {
                    Text("Create Link")
                }
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .disabled(!canCreate)
    }

    private func create() {
        guard canCreate, let playlist = libraryVM.playlist(withID: playlistID) else { return }
        focus = nil
        isCreating = true
        Task {
            defer { isCreating = false }
            do {
                created = try await service.createLink(for: playlist, mode: autoUpdate ? .live : .fixed, slug: address.isEmpty ? nil : address, owner: owner)
            } catch {
                if case PlaylistShareError.taken = error { addressState = .taken }
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Links

    private func createdCard(_ link: SharedPlaylistLink) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: link.id)
            VStack(spacing: 4) {
                Text("Link Created")
                    .font(.title3.weight(.semibold))
                Text(link.displayURL)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.center)
            }
            SharedLinkButtons(link: link, prominent: true)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func existingCard(_ links: [SharedPlaylistLink]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Active Links")
                .font(.headline)
            ForEach(Array(links.enumerated()), id: \.element.id) { index, link in
                if index > 0 { Divider() }
                HStack(spacing: 12) {
                    Image(systemName: link.mode.systemImage)
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(link.displayURL)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        link.status
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    SharedLinkButtons(link: link, compact: true)
                }
            }
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}

extension SharedPlaylistLink {
    /// "Updates Automatically", or the date of the version the page keeps.
    var status: Text {
        switch mode {
        case .live: Text("Updates Automatically")
        case .fixed: Text("Version of \(updatedAt.formatted(date: .abbreviated, time: .omitted))")
        }
    }
}

extension SharedPlaylistLink.Mode {
    var systemImage: String {
        switch self {
        case .live: "arrow.triangle.2.circlepath"
        case .fixed: "pin"
        }
    }
}

/// Share and Copy, side by side.
private struct SharedLinkButtons: View {
    let link: SharedPlaylistLink
    var prominent = false
    var compact = false
    @State private var copied = false

    var body: some View {
        if let url = URL(string: link.url) {
            if compact {
                HStack(spacing: 8) {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                            .frame(width: 22, height: 22)
                    }
                    .accessibilityLabel("Share")
                    Button(action: copy) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .frame(width: 22, height: 22)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .accessibilityLabel("Copy Link")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
            } else {
                HStack(spacing: 10) {
                    Group {
                        if prominent {
                            ShareLink(item: url) {
                                Label("Share", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glassProminent)
                        } else {
                            ShareLink(item: url) {
                                Label("Share", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.glass)
                        }
                    }
                    Button(action: copy) {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(.glass)
                }
                .controlSize(.large)
            }
        }
    }

    private func copy() {
        UIPasteboard.general.url = URL(string: link.url)
        withAnimation(.smooth) { copied = true }
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            withAnimation(.smooth) { copied = false }
        }
    }
}

// MARK: - Review

struct ShareMatchReviewView: View {
    @ObservedObject var session: ShareMatchSession
    /// A picked cover source that doesn't have the song.
    @State private var missingCover: SharedCoverSource?
    @ObservedObject private var service = PlaylistShareService.shared

    var body: some View {
        let missing = session.songs.filter { service.match(for: $0)?.trackID == nil }
        let found = session.songs.filter { service.match(for: $0)?.trackID != nil }
        List {
            if session.isMatching {
                Section {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Searching on Spotify… \(session.done) of \(session.total)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            if !missing.isEmpty {
                Section {
                    ForEach(missing) { row($0) }
                } header: {
                    Text("Not Found")
                } footer: {
                    Text("These songs are listed on the page without a preview.")
                }
            }
            if !found.isEmpty {
                Section("Found") {
                    ForEach(found) { row($0) }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .settingsBackground).ignoresSafeArea())
        .navigationTitle("Matches")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.smooth, value: service.choices)
        .alert("Cover Not Found", isPresented: Binding(get: { missingCover != nil }, set: { if !$0 { missingCover = nil } }), presenting: missingCover) { _ in
            Button("OK", role: .cancel) {}
        } message: { source in
            switch source {
            case .bandcamp: Text("This song wasn’t found on Bandcamp.")
            case .appleMusic: Text("This song wasn’t found on Apple Music.")
            case .library: Text("This song has no cover in your library.")
            case .spotify: EmptyView()
            }
        }
    }

    /// Where the page's cover comes from, for this song only.
    private func coverMenu(_ song: Song) -> some View {
        Menu {
            // Toggles, not a picker: a menu drops the title of a picker.
            Section("Cover From") {
                Toggle("Spotify (Default)", isOn: coverChoice(.spotify, for: song))
                Toggle(isOn: coverChoice(.appleMusic, for: song)) { Text(verbatim: "Apple Music") }
                Toggle(isOn: coverChoice(.bandcamp, for: song)) { Text(verbatim: "Bandcamp") }
                Toggle("Your Library", isOn: coverChoice(.library, for: song))
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Cover From")
    }

    private func coverChoice(_ source: SharedCoverSource, for song: Song) -> Binding<Bool> {
        Binding(
            get: { service.coverSource(for: song) == source },
            set: { _ in
                guard service.coverSource(for: song) != source else { return }
                Task {
                    if await !service.chooseCover(source, for: song) { missingCover = source }
                }
            }
        )
    }

    private func row(_ song: Song) -> some View {
        let match = service.match(for: song)
        return NavigationLink {
            ShareMatchPickerView(song: song, session: session)
        } label: {
            HStack(spacing: 12) {
                ArtworkImage(source: song.artworkSource, cornerRadius: 6, points: 44)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title.titleDisplay)
                        .lineLimit(1)
                    Text(song.artist.artistDisplay)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if service.fetchingCovers.contains(song.id) {
                    ProgressView()
                        .frame(width: 32, height: 32)
                } else if match?.track != nil || service.coverSource(for: song) != .spotify {
                    SpotifyCover(url: service.coverURL(for: song), size: 32)
                        .overlay(alignment: .bottomTrailing) {
                            if service.isManual(song) {
                                Image(systemName: "hand.tap.fill")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(3)
                                    .background(.tint, in: Circle())
                                    .offset(x: 5, y: 5)
                            }
                        }
                } else if match != nil, service.isManual(song) {
                    Image(systemName: "minus.circle")
                        .foregroundStyle(.secondary)
                }
                coverMenu(song)
            }
        }
    }
}

/// The candidates for one song, Spotify's search, and "No Spotify Version".
struct ShareMatchPickerView: View {
    let song: Song
    @ObservedObject var session: ShareMatchSession
    @ObservedObject private var service = PlaylistShareService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var query: String
    @State private var results: [SpotifyTrack]
    @State private var isSearching = false
    @State private var searchFailed = false

    init(song: Song, session: ShareMatchSession) {
        self.song = song
        self.session = session
        _query = State(initialValue: PlaylistShareService.SongQuery(song).searchTerm)
        _results = State(initialValue: session.candidates[song.id] ?? [])
    }

    var body: some View {
        let current = service.match(for: song)
        List {
            Section("Your Song") {
                HStack(spacing: 12) {
                    ArtworkImage(source: song.artworkSource, cornerRadius: 6, points: 52)
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title.titleDisplay)
                            .lineLimit(2)
                        Text([song.artist, song.album].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Text(Self.duration(Int(song.duration * 1000)))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if let track = current?.track, !results.contains(where: { $0.id == track.id }) {
                Section("Current Match") {
                    trackRow(track, selected: true)
                }
            }
            Section {
                if isSearching && results.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                } else if results.isEmpty {
                    Text(searchFailed ? "Spotify couldn’t be reached." : "No results.")
                        .foregroundStyle(.secondary)
                }
                ForEach(results) { track in
                    Button {
                        service.choose(track, for: song)
                        dismiss()
                    } label: {
                        trackRow(track, selected: track.id == current?.trackID)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text(verbatim: "Spotify")
            }
            Section {
                Button("No Spotify Version", systemImage: "nosign") {
                    service.choose(nil, for: song)
                    dismiss()
                }
                if service.isManual(song) {
                    Button("Use Automatic Match", systemImage: "wand.and.stars") {
                        service.choose(nil, for: song, manual: false)
                        dismiss()
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .settingsBackground).ignoresSafeArea())
        .navigationTitle(song.title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search Spotify")
        .onSubmit(of: .search) { Task { await search() } }
        .task { if results.isEmpty { await search() } }
    }

    private func trackRow(_ track: SpotifyTrack, selected: Bool) -> some View {
        HStack(spacing: 12) {
            SpotifyCover(url: track.coverURL, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .lineLimit(2)
                Text([track.artist, track.album].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if track.durationMS > 0 {
                Text(Self.duration(track.durationMS))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Image(systemName: "checkmark")
                .font(.body.weight(.semibold))
                .foregroundStyle(.tint)
                .opacity(selected ? 1 : 0)
        }
        .contentShape(Rectangle())
    }

    private func search() async {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        do {
            let found = try await SpotifyCatalog.searchTracks(term, limit: 12)
            searchFailed = false
            withAnimation(.smooth) { results = found }
            session.remember(found, for: song)
        } catch {
            searchFailed = true
        }
    }

    static func duration(_ milliseconds: Int) -> String {
        let seconds = max(0, milliseconds / 1000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct SpotifyCover: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .smooth)) { phase in
            if let image = phase.image {
                image
                    .resizable()
                    .scaledToFill()
                    .transition(.opacity)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.4))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.14, style: .continuous))
    }
}

// MARK: - Tools page

/// Tools › Manage Shared Playlists: every link, its views, its mode and
/// the way to revoke it.
struct SharedPlaylistsView: View {
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @ObservedObject private var service = PlaylistShareService.shared
    @Environment(\.openURL) private var openURL
    @State private var renaming: SharedPlaylistLink?
    @State private var newAddress = ""
    @State private var naming: SharedPlaylistLink?
    @State private var newOwner = ""
    @State private var revoking: SharedPlaylistLink?
    @State private var reviewing: ShareMatchSession?
    @State private var reviewedPlaylistID: UUID?
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Anyone with the link can see the page, even without VibePod. Revoking a link removes its page.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if service.links.isEmpty {
                    emptyCard
                        .transition(.blurReplace)
                } else {
                    ForEach(service.links) { link in
                        card(link)
                            .transition(.blurReplace)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .animation(.smooth, value: service.links)
            .animation(.smooth, value: service.gone)
        }
        .scrollIndicators(.hidden)
        .task {
            for link in service.links { await service.refresh(link) }
        }
        .alert("Change Address", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Address", text: $newAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
            Button("Cancel", role: .cancel) {}
            Button("Change") { rename() }
        } message: {
            Text("3 to 40 lowercase letters, digits or hyphens. The current address keeps working.")
        }
        .alert("Name on the Page", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Your name (optional)", text: $newOwner)
                .textContentType(.name)
            Button("Cancel", role: .cancel) {}
            Button("Save") { setOwner() }
        } message: {
            Text("Shown on this page only, as “Shared by…”. Leave it empty to hide it.")
        }
        .confirmationDialog("Revoke this link?", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }), titleVisibility: .visible, presenting: revoking) { link in
            Button("Revoke Link", role: .destructive) { revoke(link) }
        } message: { _ in
            Text("Its page will be removed: the link will no longer open.")
        }
        .sheet(item: $reviewing, onDismiss: pushAfterReview) { session in
            NavigationStack {
                ShareMatchReviewView(session: session)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(role: .confirm) { reviewing = nil }
                        }
                    }
            }
            .task { await session.run() }
        }
        .alert("Error", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "link")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No Shared Playlists")
                .font(.headline)
            Text("Share a playlist from its menu to get a link anyone can open.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private func card(_ link: SharedPlaylistLink) -> some View {
        let playlist = libraryVM.playlist(withID: link.playlistID)
        let isGone = service.gone.contains(link.id)
        let isPending = service.pending.contains(link.id)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ArtworkImage(source: playlist.flatMap { libraryVM.playlistArtwork($0) }, cornerRadius: 8, points: 56, placeholderSymbol: "music.note.list")
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(playlist?.name ?? link.playlistName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(link.displayURL)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 4) {
                        link.status
                            .layoutPriority(1)
                        if let views = link.views {
                            Text(verbatim: "·")
                            Text("\(views) views")
                                .monospacedDigit()
                                .contentTransition(.numericText())
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if isPending {
                    ProgressView()
                        .transition(.scale.combined(with: .opacity))
                }
                menu(link, playlist: playlist, isGone: isGone)
            }
            if isGone {
                HStack {
                    Text("This link no longer exists.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Remove") { service.forget(link) }
                        .buttonStyle(.glass)
                }
            } else {
                if playlist == nil {
                    Text("The playlist is no longer in your library: the page keeps its last version.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                SharedLinkButtons(link: link)
            }
        }
        .padding(16)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .animation(.smooth, value: isPending)
    }

    private func menu(_ link: SharedPlaylistLink, playlist: Playlist?, isGone: Bool) -> some View {
        Menu {
            if !isGone {
                Section {
                    Button("Open in Safari", systemImage: "safari") {
                        if let url = URL(string: link.url) { openURL(url) }
                    }
                }
                Section {
                    Button(link.mode == .live ? "Update Now" : "Update to Current Version", systemImage: "arrow.clockwise") {
                        push(link, force: true)
                    }
                    .disabled(playlist == nil)
                    Toggle("Update Automatically", systemImage: "arrow.triangle.2.circlepath", isOn: Binding(
                        get: { link.mode == .live },
                        set: { push(link, mode: $0 ? .live : .fixed, force: true) }
                    ))
                    .disabled(playlist == nil)
                    Button("Review Matches", systemImage: "checklist") {
                        guard let playlist else { return }
                        reviewedPlaylistID = playlist.id
                        reviewing = ShareMatchSession(playlistID: playlist.id, songs: libraryVM.songs(in: playlist))
                    }
                    .disabled(playlist == nil)
                    Button("Change Address…", systemImage: "character.cursor.ibeam") {
                        newAddress = link.slug
                        renaming = link
                    }
                    Button("Name on the Page…", systemImage: "person") {
                        newOwner = link.owner ?? ""
                        naming = link
                    }
                }
            }
            Section {
                Button("Revoke Link", destructiveImage: "xmark.circle") {
                    revoking = link
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .menuOrder(.fixed)
    }

    private func push(_ link: SharedPlaylistLink, mode: SharedPlaylistLink.Mode? = nil, force: Bool) {
        guard SettingsSwipe.allowsTaps else { return }
        Task {
            do {
                try await service.push(link, mode: mode, force: force)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func pushAfterReview() {
        // The new picks show up on the live pages right away.
        guard let playlistID = reviewedPlaylistID else { return }
        reviewedPlaylistID = nil
        for link in service.links(for: playlistID) where link.mode == .live {
            Task { try? await service.push(link) }
        }
    }

    private func rename() {
        guard let link = renaming else { return }
        let slug = newAddress.trimmingCharacters(in: .whitespaces).lowercased()
        guard slug != link.slug else { return }
        guard PlaylistShareService.isValidAddress(slug) else {
            errorMessage = String(localized: "This address can’t be used.")
            return
        }
        Task {
            do {
                try await service.rename(link, to: slug)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func setOwner() {
        guard let link = naming else { return }
        Task {
            do {
                try await service.setOwner(link, to: newOwner)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func revoke(_ link: SharedPlaylistLink) {
        Task {
            do {
                try await service.revoke(link)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
