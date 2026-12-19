import SwiftUI

// MARK: - Look

extension CoverPalette {
    /// A Program's tile: the palette's gradient, as on its generated covers.
    var programGradient: LinearGradient {
        LinearGradient(colors: [colors.start.color, colors.end.color], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// A Program's icon: its symbol on its colors.
struct ProgramGlyph: View {
    let symbol: String
    let palette: CoverPalette
    var side: CGFloat = 44

    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.27, style: .continuous)
            .fill(palette.programGradient)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.44, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: side, height: side)
    }
}

/// An action's icon, colored by its kind as in Shortcuts.
private struct StepIcon: View {
    let symbol: String
    let color: Color
    var side: CGFloat = 30

    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.26, style: .continuous)
            .fill(color.gradient)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: side * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: side, height: side)
    }
}

/// A value inside an action's sentence: tinted, tappable.
private struct ProgramToken: View {
    let text: String
    let tint: Color
    var isPlaceholder = false

    var body: some View {
        Text(text)
            .font(.body.weight(.semibold))
            .foregroundStyle(tint.opacity(isPlaceholder ? 0.7 : 1))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Words and tokens flowing on lines; a token too long for a line is cut
/// short instead of overflowing.
private struct TokenFlow: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let rows = arrange(width: width, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + CGFloat(max(rows.count - 1, 0)) * lineSpacing
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for (index, size) in zip(row.items, row.sizes) {
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2),
                                      proposal: ProposedViewSize(width: size.width, height: size.height))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var sizes: [CGSize] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            if size.width > width { size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if !row.items.isEmpty, row.width + spacing + size.width > width {
                rows.append(row)
                row = Row()
            }
            row.width += (row.items.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.items.append(index)
            row.sizes.append(size)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(duration: 0.3, bounce: 0.3), value: configuration.isPressed)
    }
}

// MARK: - Shelf

/// The Programs, between the pinned playlists and the list: a tile each,
/// with its play button. "Rearrange Programs" in a tile's menu starts the
/// Home Screen-style jiggle mode of the pinned shelf: hold a tile to carry
/// it, the minus badge deletes, Done saves the order.
struct ProgramsShelf: View {
    let width: CGFloat
    @ObservedObject private var store = ProgramStore.shared
    @ObservedObject private var runner = ProgramRunner.shared
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @EnvironmentObject private var playerVM: PlayerViewModel
    @State private var emptyRun: PlaybackProgram?
    @State private var pendingDelete: PlaybackProgram?

    @State private var isRearranging = false
    /// The working order while rearranging.
    @State private var order: [UUID] = []
    /// The tile being carried; its slot stays empty while it floats.
    @State private var dragged: PlaybackProgram?
    @State private var floatOrigin: CGPoint = .zero
    @State private var floatSize: CGSize = .zero
    @State private var isLifted = false
    /// Finger minus tile origin, kept for the whole drag.
    @State private var grabOffset: CGSize = .zero
    /// Each tile's slot, in the column's coordinates.
    @State private var frames: [UUID: CGRect] = [:]
    @State private var swapCount = 0

    private static let space = "programsShelf"

    private var shown: [PlaybackProgram] {
        guard isRearranging else { return store.programs }
        return order.compactMap(store.program(withID:))
    }

    var body: some View {
        if !store.programs.isEmpty {
            // Long and low, one under the other.
            let tileSize = CGSize(width: width > 0 ? width - 40 : 335, height: 60)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    SectionHeader(title: "Programs")
                    Spacer()
                    if isRearranging {
                        Button("Done") { finish() }
                            .font(.body.weight(.semibold))
                            .buttonStyle(.glass)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    } else {
                        Button("New Program…", systemImage: "plus") { store.newProgram() }
                            .labelStyle(.iconOnly)
                            .font(.body.weight(.semibold))
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 20)

                VStack(spacing: 10) {
                    ForEach(shown) { program in
                        if isRearranging {
                            rearrangedTile(program, size: tileSize)
                        } else {
                            tile(program, size: tileSize)
                                .transition(.scale(scale: 0.94).combined(with: .opacity))
                        }
                    }
                }
                .overlay(alignment: .topLeading) { floatingTile(size: tileSize) }
                .coordinateSpace(name: Self.space)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }
            .animation(.smooth(duration: 0.3), value: isRearranging)
            .sensoryFeedback(.impact(weight: .medium), trigger: isRearranging) { _, new in new }
            .sensoryFeedback(.impact(weight: .light), trigger: isLifted) { _, new in new }
            .sensoryFeedback(.selection, trigger: swapCount)
            .onChange(of: store.programs.map(\.id)) { _, ids in
                // Added or deleted meanwhile (here or on another device).
                guard isRearranging else { return }
                order = order.filter(ids.contains) + ids.filter { !order.contains($0) }
                if order.count < 2 { finish() }
            }
            .onDisappear { if isRearranging { finish() } }
            .alert("Nothing to Play", isPresented: Binding(get: { emptyRun != nil }, set: { if !$0 { emptyRun = nil } })) {
                if let program = emptyRun {
                    Button("Edit Program") { store.edit(program) }
                }
                Button("OK", role: .cancel) {}
            } message: {
                Text("None of this program’s actions found songs in your library.")
            }
            .confirmationDialog("Delete “\(pendingDelete?.name ?? "")”?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
                Button("Delete Program", role: .destructive) {
                    if let program = pendingDelete { withAnimation(.smooth) { store.delete(program) } }
                }
            } message: {
                Text("Your songs stay in your library.")
            }
        }
    }

    private func runState(of program: PlaybackProgram) -> ProgramTile.RunState {
        runner.activeID == program.id ? .playing(step: runner.currentStep, of: runner.stepCount)
            : runner.paused[program.id].map { .paused(step: $0.step, of: $0.stepCount) } ?? .idle
    }

    private func tileView(_ program: PlaybackProgram, size: CGSize) -> ProgramTile {
        ProgramTile(program: program, summary: program.subtitle(in: libraryVM), size: size, state: runState(of: program),
                    stopsAt: runner.activeID == program.id ? runner.stopsAt : nil,
                    onPlay: { play(program) }, onPause: { pause(program) }, onStop: { stop(program) },
                    onEdit: { store.edit(program) })
    }

    private func tile(_ program: PlaybackProgram, size: CGSize) -> some View {
        let state = runState(of: program)
        return tileView(program, size: size)
            .contextMenu {
                switch state {
                case .idle:
                    Button("Play", systemImage: "play.fill") { play(program) }
                case .playing:
                    Button("Pause", systemImage: "pause.fill") { pause(program) }
                    Button("Stop", systemImage: "xmark") { stop(program) }
                case .paused:
                    Button("Resume", systemImage: "play.fill") { play(program) }
                    Button("Play from the Start", systemImage: "backward.end.fill") { start(program) }
                    Button("Stop", systemImage: "xmark") { stop(program) }
                }
                Button("Edit", systemImage: "slider.horizontal.3") { store.edit(program) }
                Button("Duplicate", systemImage: "plus.square.on.square") { withAnimation(.smooth) { store.duplicate(program) } }
                if store.programs.count > 1 {
                    Button("Rearrange Programs", systemImage: "arrow.up.arrow.down") { startRearranging() }
                }
                Divider()
                Button("Delete", destructiveImage: "trash") { pendingDelete = program }
            }
    }

    // MARK: Rearranging

    private func rearrangedTile(_ program: PlaybackProgram, size: CGSize) -> some View {
        tileView(program, size: size)
            .allowsHitTesting(false)
            .overlay(alignment: .topLeading) { deleteBadge(program) }
            // Wide tiles: a smaller angle, or their ends would swing.
            .modifier(Jiggle(isOn: true, seed: program.id.hashValue, amplitude: 0.6))
            .contentShape(Rectangle())
            // The carried tile floats above; its slot stays empty.
            .opacity(dragged?.id == program.id ? 0 : 1)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { frames[program.id] = $0 }
            .gesture(PickUpGesture(space: Self.space) { finger in
                pickUp(program, at: finger)
            } onMove: { finger in
                move(to: finger)
            } onEnd: {
                drop()
            })
    }

    @ViewBuilder
    private func floatingTile(size: CGSize) -> some View {
        if let dragged {
            tileView(dragged, size: size)
                .frame(width: floatSize.width, height: floatSize.height, alignment: .topLeading)
                .scaleEffect(isLifted ? 1.04 : 1)
                .shadow(color: .black.opacity(isLifted ? 0.35 : 0), radius: 18, y: 10)
                .offset(x: floatOrigin.x, y: floatOrigin.y)
                .allowsHitTesting(false)
        }
    }

    private func deleteBadge(_ program: PlaybackProgram) -> some View {
        Button {
            pendingDelete = program
        } label: {
            Image(systemName: "minus")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.primary)
                .frame(width: 26, height: 26)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .offset(x: -9, y: -9)
        .transition(.scale.combined(with: .opacity))
        .accessibilityLabel("Delete \(program.name)")
    }

    private func startRearranging() {
        order = store.programs.map(\.id)
        isRearranging = true
    }

    private func finish() {
        dragged = nil
        isLifted = false
        if isRearranging { store.setOrder(order) }
        isRearranging = false
    }

    private func pickUp(_ program: PlaybackProgram, at finger: CGPoint) {
        guard dragged == nil, let slot = frames[program.id] else { return }
        grabOffset = CGSize(width: finger.x - slot.minX, height: finger.y - slot.minY)
        floatSize = slot.size
        floatOrigin = slot.origin
        dragged = program
        withAnimation(.spring(duration: 0.25, bounce: 0.3)) { isLifted = true }
    }

    /// Puts the floating tile under the finger and its slot under the tile.
    private func move(to finger: CGPoint) {
        guard let id = dragged?.id else { return }
        floatOrigin = CGPoint(x: finger.x - grabOffset.width, y: finger.y - grabOffset.height)
        guard let target = order.first(where: { $0 != id && (frames[$0]?.contains(finger) ?? false) }),
              let from = order.firstIndex(of: id),
              let to = order.firstIndex(of: target) else { return }
        withAnimation(.spring(duration: 0.35, bounce: 0.15)) {
            order.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
        swapCount += 1
    }

    private func drop() {
        guard let program = dragged else { return }
        // Settle into the slot, then hand back to the column.
        withAnimation(.spring(duration: 0.35, bounce: 0.2)) {
            if let slot = frames[program.id] { floatOrigin = slot.origin }
            isLifted = false
        } completion: {
            if dragged?.id == program.id { dragged = nil }
        }
    }

    /// Resumes a paused Program, or starts it.
    private func play(_ program: PlaybackProgram) {
        if runner.paused[program.id] != nil, runner.resume(program.id, library: libraryVM) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return
        }
        start(program)
    }

    private func start(_ program: PlaybackProgram) {
        if runner.run(program, library: libraryVM, player: playerVM) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            emptyRun = program
        }
    }

    private func pause(_ program: PlaybackProgram) {
        guard runner.activeID == program.id else { return }
        runner.pause()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// Playing: the music stops. Paused: its progress goes.
    private func stop(_ program: PlaybackProgram) {
        if runner.activeID == program.id {
            runner.end()
            MusicPlayerService.shared.pause()
        }
        runner.forget(program.id)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

private struct ProgramTile: View {
    enum RunState: Equatable {
        case idle
        case playing(step: Int?, of: Int)
        case paused(step: Int?, of: Int)

        var isRunning: Bool { self != .idle }
    }

    let program: PlaybackProgram
    /// Under its name: what it plays, or its description off, how many
    /// actions and how long (`PlaybackProgram.subtitle(in:)`).
    let summary: String
    let size: CGSize
    let state: RunState
    /// Playing, when its sleep timer stops it.
    var stopsAt: Date?
    let onPlay: () -> Void
    let onPause: () -> Void
    let onStop: () -> Void
    let onEdit: () -> Void

    @Namespace private var glass
    private static let cornerRadius: CGFloat = 18
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous) }
    private var isPlaying: Bool { if case .playing = state { true } else { false } }

    var body: some View {
        Button(action: onEdit) {
            HStack(spacing: 14) {
                Image(systemName: program.symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(program.name)
                        .font(.headline)
                        .lineLimit(1)
                    subtitle
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                        .contentTransition(.opacity)
                }
                Spacer(minLength: state.isRunning ? 104 : 52)
            }
            .foregroundStyle(.white)
            .padding(.leading, 16)
            .frame(width: size.width, height: size.height, alignment: .leading)
            .background {
                ZStack {
                    program.palette.programGradient
                    LinearGradient(colors: [.clear, .black.opacity(0.16)], startPoint: .leading, endPoint: .trailing)
                }
            }
            .clipShape(shape)
            .overlay { GlassRim(cornerRadius: Self.cornerRadius, intensity: 1.5) }
            .overlay {
                shape.strokeBorder(.white.opacity(isPlaying ? 0.55 : state.isRunning ? 0.3 : 0), lineWidth: 2)
            }
            .shadow(color: program.palette.colors.end.color.opacity(isPlaying ? 0.55 : 0.22), radius: isPlaying ? 16 : 8, y: 6)
            .contentShape(.contextMenuPreview, shape)
        }
        .buttonStyle(PressScaleStyle())
        .overlay(alignment: .trailing) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    if state.isRunning {
                        control(isPlaying ? "pause.fill" : "play.fill", id: "pause",
                                label: isPlaying ? Text("Pause") : Text("Resume"),
                                action: isPlaying ? onPause : onPlay)
                    }
                    control(state.isRunning ? "xmark" : "play.fill", id: "main",
                            label: state.isRunning ? Text("Stop") : Text("Play \(program.name)"),
                            action: state.isRunning ? onStop : onPlay)
                }
            }
            .padding(.trailing, 10)
        }
        // Lifted with its buttons (they keep their own glass highlight).
        .contentShape(.hoverEffect, shape)
        .hoverEffect(.lift)
        .animation(.smooth, value: state)
    }

    private func control(_ symbol: String, id: String, label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 40, height: 40)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(.white.opacity(0.12)).interactive(), in: .circle)
        .glassEffectID(id, in: glass)
        .accessibilityLabel(label)
    }

    @ViewBuilder private var subtitle: some View {
        if case .playing(let step?, let stepCount) = state {
            HStack(spacing: 4) {
                Image(systemName: "waveform")
                    .uncoveredSymbolEffect(.variableColor.iterative.reversing)
                Text("Step \(step + 1) of \(stepCount)")
                // When its sleep timer stops it.
                if let stopsAt {
                    Text(verbatim: "·")
                    Image(systemName: "moon.fill")
                    Text(stopsAt, style: .time)
                }
            }
        } else if case .paused(let step, let stepCount) = state {
            HStack(spacing: 4) {
                Image(systemName: "pause.fill")
                Text("Paused")
                if let step {
                    Text(verbatim: "·")
                    Text("Step \(step + 1) of \(stepCount)")
                }
            }
        } else {
            HStack(spacing: 4) {
                Text(summary)
                // Its outline already counts the sleep timer.
                if program.summaryVisible, let minutes = program.stopAfter {
                    Text(verbatim: "·")
                    Image(systemName: "moon.fill")
                    Text(ProgramFormat.minutes(minutes))
                }
            }
        }
    }
}

// MARK: - Summary

extension PlaybackProgram {
    /// "Show Description", on by default.
    var summaryVisible: Bool {
        get { showsSummary ?? true }
        set { showsSummary = newValue ? nil : false }
    }

    /// Under its name, on its tile and in the widget: its description, or
    /// with that off, its outline.
    @MainActor
    func subtitle(in library: LibraryViewModel) -> String {
        summaryVisible ? summary(in: library) : outline(in: library)
    }

    /// How many actions, and about how long it plays: "2 actions · 45 min".
    @MainActor
    func outline(in library: LibraryViewModel) -> String {
        guard !steps.isEmpty else { return String(localized: "No Actions") }
        let count = steps.count == 1 ? String(localized: "1 action") : String(localized: "\(steps.count) actions")
        guard let duration = ProgramEstimates.duration(of: self, in: library) else { return count }
        return "\(count) · \(ProgramFormat.duration(duration))"
    }

    /// What the Program plays, in a few words, under its name: "Library,
    /// Shuffled", "Kid A, then Radiohead", "Kid A, then 3 more".
    @MainActor
    func summary(in library: LibraryViewModel) -> String {
        guard let first = steps.first else { return String(localized: "No Actions") }
        let text: String
        if steps.count == 1 {
            let title = first.shortTitle(in: library)
            if first.kind != .song, first.amount != .all {
                text = "\(title) · \(first.amount.title)"
            } else if first.kind != .song, first.order == .shuffled {
                text = String(localized: "\(title), Shuffled", comment: "A program that plays one source in random order: “Library, Shuffled”")
            } else {
                text = title
            }
        } else if steps.count == 2 {
            text = String(localized: "\(first.shortTitle(in: library)), then \(steps[1].shortTitle(in: library))", comment: "A program's two steps: “Kid A, then Radiohead”")
        } else {
            text = String(localized: "\(first.shortTitle(in: library)), then \(steps.count - 1) more", comment: "A program's first step and how many follow: “Kid A, then 3 more”")
        }
        // "années 1990" opening the line.
        return text.prefix(1).localizedUppercase + text.dropFirst()
    }
}

// MARK: - Sentences

extension ProgramStep.Kind {
    /// The source still to pick, in its token.
    var placeholder: String {
        switch self {
        case .song: String(localized: "Song")
        case .album: String(localized: "Album")
        case .artist: String(localized: "Artist")
        case .genre: String(localized: "Genre")
        case .playlist: String(localized: "Playlist")
        case .decade: String(localized: "Decade")
        case .selection: String(localized: "Smart Pick")
        case .library: String(localized: "your library")
        }
    }

    /// The word between the amount and the source.
    var connector: String {
        switch self {
        case .artist: String(localized: "by", comment: "Program action: Play [all the songs] by [Artist]")
        case .decade: String(localized: "from the", comment: "Program action: Play [all the songs] from the [1990s]")
        default: String(localized: "from", comment: "Program action: Play [3 songs] from [Album]")
        }
    }

    var pickerTitle: String {
        switch self {
        case .song: String(localized: "Songs")
        case .album: String(localized: "Albums")
        case .artist: String(localized: "Artists")
        case .genre: String(localized: "Genres")
        case .playlist: String(localized: "Playlists")
        case .decade: String(localized: "Decades")
        case .selection: String(localized: "Smart Picks")
        case .library: String(localized: "Library")
        }
    }
}

extension ProgramStep {
    /// Takes the source picked in `other`, keeping how much and how it plays.
    mutating func adoptSource(of other: ProgramStep) {
        songID = other.songID
        album = other.album
        name = other.name
        playlistID = other.playlistID
        decade = other.decade
        selection = other.selection
    }

    func hasSameSource(as other: ProgramStep) -> Bool {
        songID == other.songID && album == other.album && name == other.name
            && playlistID == other.playlistID && decade == other.decade && selection == other.selection
    }

    @MainActor
    func sourceTitle(in library: LibraryViewModel) -> String? {
        switch kind {
        case .song: songID.flatMap { id in library.songs.first { $0.id == id } }?.title
        case .album: album?.name
        case .artist, .genre: name
        case .playlist: playlistID.flatMap { id in library.playlists.first { $0.id == id } }?.name
        case .decade: decade.map { String(localized: "\(String($0))s", comment: "A decade in a program action: from the [1990s]") }
        case .selection: selection?.title
        case .library: kind.placeholder
        }
    }

    /// The step in a word or two, for a tile: its album, artist, playlist…
    /// A song played more than once says how many times.
    @MainActor
    func shortTitle(in library: LibraryViewModel) -> String {
        if kind == .library { return String(localized: "Library") }
        guard hasSource, let title = sourceTitle(in: library) else { return kind.placeholder }
        if kind == .song, repeats > 1 { return String(localized: "\(title) ×\(repeats)", comment: "A song played several times in a row, in a program's summary") }
        return title
    }

    var hasSource: Bool {
        switch kind {
        case .song: songID != nil
        case .album: album != nil
        case .artist, .genre: name != nil
        case .playlist: playlistID != nil
        case .decade: decade != nil
        case .selection: selection != nil
        case .library: true
        }
    }

    static func timesTitle(_ count: Int) -> String {
        switch count {
        case 1: String(localized: "once")
        case 2: String(localized: "twice")
        default: String(localized: "\(count) times")
        }
    }

    /// Can leave something out: steps with more than one song to pick from.
    var canLeaveOut: Bool { kind != .song && hasSource }

    /// "except “Intro”", "except 3 songs"…
    @MainActor
    func leftOutTitle(in library: LibraryViewModel) -> String? {
        let items = leftOut
        guard let first = items.first else { return nil }
        if items.count == 1 {
            return String(localized: "except “\(first.name(in: library))”", comment: "Program action: Play all the songs from [Album] [except “Intro”]")
        }
        let count = items.count
        guard items.allSatisfy({ $0.category == first.category }) else {
            return String(localized: "except \(count) items", comment: "Program action: Play all the songs from [the 1990s] [except 4 items] (songs, albums, artists or genres)")
        }
        switch first.category {
        case .songs: return String(localized: "except \(count) songs", comment: "Program action: Play all the songs from [Album] [except 3 songs]")
        case .albums: return String(localized: "except \(count) albums", comment: "Program action: Play all the songs by [Artist] [except 2 albums]")
        case .artists: return String(localized: "except \(count) artists", comment: "Program action: Play all the songs from [Genre] [except 2 artists]")
        case .genres: return String(localized: "except \(count) genres", comment: "Program action: Play all the songs from [your library] [except 2 genres]")
        }
    }
}

extension ProgramStep.Exclusion {
    var category: ProgramExclusionPicker.Category {
        switch self {
        case .song: .songs
        case .album: .albums
        case .artist: .artists
        case .genre: .genres
        }
    }

    @MainActor
    func name(in library: LibraryViewModel) -> String {
        switch self {
        case let .song(id): library.song(withID: id)?.title ?? String(localized: "Not in Library")
        case let .album(id): library.album(withID: id)?.title ?? id.name
        case let .artist(name), let .genre(name): name
        }
    }
}

// MARK: - Action card

private struct ProgramStepCard: View {
    @Binding var step: ProgramStep
    let isFirst: Bool
    let isMissing: Bool
    let sourceTitle: String?
    let leftOutTitle: String?
    let onChooseSource: () -> Void
    let onLeaveOut: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void

    private var tint: Color { step.kind.color }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StepIcon(symbol: step.kind == .selection ? (step.selection?.symbol ?? step.kind.symbol) : step.kind.symbol, color: tint)
            TokenFlow {
                sentence
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 3)
            Menu {
                if step.kind.needsSource {
                    Button("Change \(step.kind.placeholder)…", systemImage: "arrow.triangle.2.circlepath") { onChooseSource() }
                }
                if step.canLeaveOut {
                    Button("Choose What Plays…", systemImage: "checklist") { onLeaveOut() }
                }
                Button("Duplicate", systemImage: "plus.square.on.square") { onDuplicate() }
                Button("Delete", destructiveImage: "trash") { onDelete() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var sentence: some View {
        Text("Play", comment: "Program action, before what plays")
        if step.kind == .song {
            sourceToken
            Menu {
                Picker("Times", selection: $step.repeats.animation(.smooth)) {
                    ForEach(1...10, id: \.self) { Text(ProgramStep.timesTitle($0)).tag($0) }
                }
            } label: {
                ProgramToken(text: ProgramStep.timesTitle(step.repeats), tint: tint)
            }
        } else {
            amountToken
            Text(step.kind.connector)
            sourceToken
            if let leftOutTitle {
                Button(action: onLeaveOut) {
                    ProgramToken(text: leftOutTitle, tint: tint)
                }
                .buttonStyle(.borderless)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            orderToken
            if !isFirst {
                Menu {
                    Picker("Songs Played Before", selection: $step.skipsEarlier.animation(.smooth)) {
                        Text("Leave Out Songs Played Before").tag(true)
                        Text("Include Songs Played Before").tag(false)
                    }
                } label: {
                    ProgramToken(text: step.skipsEarlier ? String(localized: "except those played before") : String(localized: "including those played before"), tint: tint)
                }
            }
        }
    }

    @ViewBuilder private var sourceToken: some View {
        switch step.kind {
        case .library:
            ProgramToken(text: step.kind.placeholder, tint: tint)
        case .selection:
            Menu {
                Picker("Smart Pick", selection: $step.selection.animation(.smooth)) {
                    ForEach(ProgramStep.offeredSelections) { selection in
                        Label(selection.title, systemImage: selection.symbol).tag(Optional(selection))
                    }
                }
            } label: {
                ProgramToken(text: sourceTitle ?? step.kind.placeholder, tint: tint)
            }
        default:
            Button(action: onChooseSource) {
                if isMissing, step.hasSource {
                    ProgramToken(text: sourceTitle ?? String(localized: "Not in Library"), tint: .red)
                } else {
                    ProgramToken(text: sourceTitle ?? step.kind.placeholder, tint: tint, isPlaceholder: !step.hasSource)
                }
            }
            .buttonStyle(.borderless)
        }
    }

    private var amountToken: some View {
        Menu {
            Picker("Amount", selection: $step.amount.animation(.smooth)) {
                Text("All the Songs").tag(ProgramStep.Amount.all)
            }
            Picker("A Number of Songs", selection: $step.amount.animation(.smooth)) {
                ForEach(ProgramStep.Amount.songChoices, id: \.self) { count in
                    Text(ProgramStep.Amount.songs(count).title).tag(ProgramStep.Amount.songs(count))
                }
            }
            .pickerStyle(.menu)
            Picker("A Duration", selection: $step.amount.animation(.smooth)) {
                ForEach(ProgramStep.Amount.minuteChoices, id: \.self) { minutes in
                    Text(ProgramFormat.minutes(minutes)).tag(ProgramStep.Amount.minutes(minutes))
                }
            }
            .pickerStyle(.menu)
        } label: {
            ProgramToken(text: step.amount.title, tint: tint)
        }
    }

    private var orderToken: some View {
        Menu {
            Picker("Order", selection: $step.order.animation(.smooth)) {
                Label(step.kind == .selection ? String(localized: "Ranked") : String(localized: "In Order"), systemImage: "list.number")
                    .tag(ProgramStep.Order.inOrder)
                Label("Shuffled", systemImage: "shuffle").tag(ProgramStep.Order.shuffled)
            }
        } label: {
            ProgramToken(text: step.order == .shuffled ? String(localized: "shuffled") : (step.kind == .selection ? String(localized: "ranked") : String(localized: "in order")), tint: tint)
        }
    }
}

// MARK: - Time scale

/// Down the left of the editor's actions: about when each one starts,
/// and when the Program ends.
/// Where each action's card sits on screen, for the time scale in the margin.
@MainActor @Observable
private final class ProgramCardFrames {
    var cards: [UUID: CGRect] = [:]
}

/// The editor's time scale: a ruler's fine notches in the margin, against
/// the screen's edge, with the minute each action starts at (and the
/// end's). Between two marks the notches count that action's minutes, so a
/// long one has more. Drawn over the list, so the cards keep their place.
private struct ProgramTimeRuler: View {
    struct Mark: Hashable {
        let step: UUID
        let seconds: TimeInterval
        var minutes: Int { Int((seconds / 60).rounded()) }
        /// The last action's bottom: when the Program ends.
        var isEnd = false
        /// The end comes from the sleep timer.
        var isAsleep = false
        /// Starts after the sleep timer: never reached.
        var isPastEnd = false
    }

    let frames: ProgramCardFrames
    let marks: [Mark]

    /// The card's first line, from its content's top.
    private static let lineY: CGFloat = 21
    /// The row's own inset: its content starts this far into the card.
    private static let rowInset: CGFloat = 20
    /// No notch this close to a label.
    private static let gap: CGFloat = 12
    /// Notches at least this far apart: a long action gets coarser ones.
    private static let spacing: CGFloat = 5
    /// Minutes between two notches, finest first: every fifth is long, on a
    /// round time (1, 2, 5, 10, 15, 30 minutes…).
    private static let units: [Double] = [0.2, 0.4, 1, 2, 3, 6, 12, 30, 60]
    private static let fade: CGFloat = 18

    var body: some View {
        GeometryReader { proxy in
            let origin = proxy.frame(in: .global).origin
            let placed: [(mark: Mark, y: CGFloat)] = marks.compactMap { mark in
                guard let card = frames.cards[mark.step] else { return nil }
                return (mark, (mark.isEnd ? card.maxY - Self.lineY : card.minY + Self.lineY) - origin.y)
            }
            let margin = marks.first.flatMap { frames.cards[$0.step] }.map { $0.minX - Self.rowInset - origin.x } ?? 16
            let x = max(margin, 12) / 2
            ZStack(alignment: .topLeading) {
                let notches = Self.notches(between: placed)
                Path { path in
                    for notch in notches where !notch.isLong {
                        path.move(to: CGPoint(x: 0, y: notch.y))
                        path.addLine(to: CGPoint(x: 4, y: notch.y))
                    }
                }
                .stroke(.quaternary, lineWidth: 1)
                Path { path in
                    for notch in notches where notch.isLong {
                        path.move(to: CGPoint(x: 0, y: notch.y))
                        path.addLine(to: CGPoint(x: 7, y: notch.y))
                    }
                }
                .stroke(.tertiary, lineWidth: 1)
                ForEach(placed, id: \.mark) { item in
                    label(item.mark)
                        .frame(width: max(margin - 2, 10))
                        .position(x: x, y: item.y)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // Not under the bars: faded in below them.
            .mask {
                VStack(spacing: 0) {
                    Color.clear.frame(height: proxy.safeAreaInsets.top)
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: Self.fade)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: Self.fade)
                    Color.clear.frame(height: proxy.safeAreaInsets.bottom)
                }
                .ignoresSafeArea()
            }
        }
        .animation(.smooth, value: marks)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// A notch per unit of time between each mark and the next, placed
    /// along the space between them; one in five is longer.
    private static func notches(between placed: [(mark: Mark, y: CGFloat)]) -> [(y: CGFloat, isLong: Bool)] {
        var notches: [(y: CGFloat, isLong: Bool)] = []
        for (above, below) in zip(placed, placed.dropFirst()) {
            let from = above.mark.seconds / 60, to = below.mark.seconds / 60
            let height = below.y - above.y
            guard to > from, height > gap * 2 else { continue }
            let perMinute = height / (to - from)
            guard let unit = units.first(where: { perMinute * $0 >= spacing }) else { continue }
            let long = unit * 5
            var step = (from / unit).rounded(.down) + 1
            while step * unit < to {
                let time = step * unit
                let y = above.y + (time - from) * perMinute
                if y > above.y + gap, y < below.y - gap {
                    let isLong = abs((time / long).rounded() * long - time) < unit / 10
                    notches.append((y, isLong))
                }
                step += 1
            }
        }
        return notches
    }

    private func label(_ mark: Mark) -> some View {
        VStack(spacing: -1) {
            Text(mark.minutes, format: .number)
                .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(mark.isPastEnd ? .quaternary : .tertiary)
                .contentTransition(.numericText(value: Double(mark.minutes)))
            Group {
                if mark.isAsleep {
                    Image(systemName: "moon.zzz.fill")
                } else {
                    Text("min", comment: "Minutes, under a number on the Program editor's time scale")
                }
            }
            .font(.system(size: 7, weight: .medium))
            .foregroundStyle(.quaternary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }
}

// MARK: - Editor

struct ProgramEditorView: View {
    private struct StepRef: Identifiable { let id: UUID }

    let isNew: Bool
    private let original: PlaybackProgram
    @State private var program: PlaybackProgram
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @EnvironmentObject private var playerVM: PlayerViewModel
    @ObservedObject private var runner = ProgramRunner.shared

    @State private var showsActions = false
    /// Read by the time scale only: scrolling redraws nothing else.
    @State private var cardFrames = ProgramCardFrames()
    @State private var showsIcon = false
    @State private var showsDescribe = false
    @State private var sourceStep: StepRef?
    @State private var leaveOutStep: StepRef?
    @State private var confirmsDelete = false
    @State private var confirmsDiscard = false
    @State private var estimate = ProgramResolver.Plan()
    @State private var generation: Task<Void, Never>?
    @State private var isGenerating = false
    @State private var generationError: String?
    @FocusState private var nameFocused: Bool

    init(request: ProgramEditorRequest) {
        isNew = request.isNew
        original = request.program
        _program = State(initialValue: request.program)
    }

    private var hasChanges: Bool { program != original }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    header
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))

                Section {
                    ForEach($program.steps) { $step in
                        let id = step.id
                        ProgramStepCard(step: $step,
                                        isFirst: program.steps.first?.id == step.id,
                                        isMissing: estimate.missing.contains(step.id),
                                        sourceTitle: step.sourceTitle(in: libraryVM),
                                        leftOutTitle: step.leftOutTitle(in: libraryVM),
                                        onChooseSource: { sourceStep = StepRef(id: step.id) },
                                        onLeaveOut: { leaveOutStep = StepRef(id: step.id) },
                                        onDuplicate: { duplicate(step) },
                                        onDelete: { remove(step) })
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { [cardFrames] frame in
                                cardFrames.cards[id] = frame
                            }
                    }
                    .onMove { source, destination in
                        withAnimation(.smooth) { program.steps.move(fromOffsets: source, toOffset: destination) }
                    }
                    .onDelete { offsets in
                        withAnimation(.smooth) { program.steps.remove(atOffsets: offsets) }
                    }
                    if isGenerating {
                        generatingRow
                    }
                    if program.steps.isEmpty, !isGenerating {
                        emptyState
                    }
                } header: {
                    if !program.steps.isEmpty { Text("Actions") }
                } footer: {
                    if !program.steps.isEmpty { estimateFooter }
                }

                Section {
                    sleepCard
                } header: {
                    Text("When It Ends")
                } footer: {
                    Text("Playback stops even if songs are left, like a sleep timer.")
                }

                Section {
                    Toggle("Show Description", isOn: $program.summaryVisible.animation(.smooth))
                } footer: {
                    if !program.steps.isEmpty {
                        // What shows instead, with it off.
                        Text("Under its name, on the Playlists page and in the widget: “\(program.subtitle(in: libraryVM))”.")
                            .contentTransition(.opacity)
                    }
                }

                if !isNew {
                    Section {
                        Button("Delete Program", role: .destructive) { confirmsDelete = true }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .listRowSpacing(10)
            .overlay { ProgramTimeRuler(frames: cardFrames, marks: rulerMarks) }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) { bottomBar }
            .navigationTitle(isNew ? "New Program" : "Edit Program")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) {
                        if hasChanges { confirmsDiscard = true } else { close() }
                    }
                    .confirmationDialog("Discard your changes?", isPresented: $confirmsDiscard, titleVisibility: .visible) {
                        Button("Discard Changes", role: .destructive) { close() }
                        Button("Keep Editing", role: .cancel) {}
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Create" : "Done", systemImage: "checkmark", role: .confirm) { save(); close() }
                        .disabled(program.steps.isEmpty || isGenerating)
                }
            }
            .interactiveDismissDisabled(hasChanges)
            .task(id: program.steps) {
                estimate = ProgramResolver.resolve(program, library: libraryVM)
            }
            .sheet(isPresented: $showsActions) {
                ProgramActionLibrary { step in
                    withAnimation(.spring(duration: 0.45, bounce: 0.2)) { program.steps.append(step) }
                }
            }
            .sheet(isPresented: $showsIcon) {
                ProgramIconPicker(symbol: $program.symbol, palette: $program.palette)
            }
            .sheet(isPresented: $showsDescribe) {
                ProgramDescribeSheet(replaces: !program.steps.isEmpty) { text in generate(text) }
            }
            .sheet(item: $sourceStep) { ref in
                if let step = program.steps.first(where: { $0.id == ref.id }) {
                    NavigationStack {
                        ProgramSourcePicker(kind: step.kind) { picked in
                            if let index = program.steps.firstIndex(where: { $0.id == ref.id }) {
                                withAnimation(.smooth) {
                                    if !program.steps[index].hasSameSource(as: picked) { program.steps[index].leftOut = [] }
                                    program.steps[index].adoptSource(of: picked)
                                }
                            }
                            sourceStep = nil
                        }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Cancel", systemImage: "xmark", role: .cancel) { sourceStep = nil }
                            }
                        }
                    }
                }
            }
            .sheet(item: $leaveOutStep) { ref in
                if let index = program.steps.firstIndex(where: { $0.id == ref.id }) {
                    ProgramExclusionPicker(step: $program.steps[index])
                }
            }
            .confirmationDialog("Delete “\(program.name)”?", isPresented: $confirmsDelete, titleVisibility: .visible) {
                Button("Delete Program", role: .destructive) {
                    ProgramStore.shared.delete(original)
                    close()
                }
            } message: {
                Text("Your songs stay in your library.")
            }
            .alert("\(AIProvider.current.name)", isPresented: Binding(get: { generationError != nil }, set: { if !$0 { generationError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(generationError ?? "")
            }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 14) {
            Button { showsIcon = true } label: {
                ProgramGlyph(symbol: program.symbol, palette: program.palette, side: 84)
                    .shadow(color: program.palette.colors.end.color.opacity(0.4), radius: 14, y: 8)
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "pencil")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 26, height: 26)
                            .glassEffect(.regular, in: .circle)
                            .offset(x: 6, y: 6)
                    }
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Change Icon")

            TextField("Program Name", text: $program.name)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
                .submitLabel(.done)
                .focused($nameFocused)

            if AIFeatures.isAvailable {
                Button {
                    showsDescribe = true
                } label: {
                    Label("Describe It to \(AIProvider.current.name)", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.glass)
                .disabled(isGenerating)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    // MARK: Rows

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.stack.badge.play")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)
            Text("Build Your Program")
                .font(.headline)
            Text("Add actions one after another: a song, an album, an artist… They play in that order, picked again every time.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 8)
    }

    private var generatingRow: some View {
        HStack(spacing: 12) {
            ProgressView()
                .frame(width: 30, height: 30)
            Text(program.steps.isEmpty ? "\(AIProvider.current.name) is building your program…" : "\(AIProvider.current.name) is adding actions…")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .phaseAnimator([0.45, 1]) { text, opacity in text.opacity(opacity) } animation: { _ in .easeInOut(duration: 0.9) }
            Spacer()
            Button("Stop") { generation?.cancel() }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
        }
        .padding(.vertical, 6)
        .moveDisabled(true)
        .deleteDisabled(true)
    }

    /// The time scale's minutes: when each action starts, and the end.
    private var rulerMarks: [ProgramTimeRuler.Mark] {
        guard !isGenerating else { return [] }
        let times = stepTimes
        guard times.starts.count == program.steps.count, let last = program.steps.last else { return [] }
        var marks = zip(program.steps, times.starts).map { step, start in
            ProgramTimeRuler.Mark(step: step.id, seconds: start,
                                  isPastEnd: times.stop.map { start >= $0 } ?? false)
        }
        if let end = times.end {
            marks.append(.init(step: last.id, seconds: end, isEnd: true, isAsleep: times.endsAsleep))
        }
        return marks
    }

    /// When each action starts, and when the Program ends (on its sleep
    /// timer, if that comes first): its songs as picked for the estimate.
    private var stepTimes: (starts: [TimeInterval], end: TimeInterval?, stop: TimeInterval?, endsAsleep: Bool) {
        var elapsed: [TimeInterval] = [0]
        elapsed.reserveCapacity(estimate.songs.count + 1)
        for song in estimate.songs { elapsed.append(elapsed[elapsed.count - 1] + song.duration) }
        let starts = !estimate.songs.isEmpty && estimate.stepStarts.count == program.steps.count
            ? estimate.stepStarts.map { elapsed[min($0, elapsed.count - 1)] }
            : []
        let total = elapsed[elapsed.count - 1]
        let stop = program.stopAfter.map { TimeInterval($0 * 60) }
        let end: TimeInterval? = estimate.songs.isEmpty ? nil : min(total, stop ?? total)
        return (starts, end, stop, stop.map { $0 < total } ?? false)
    }

    @ViewBuilder private var estimateFooter: some View {
        if estimate.songs.isEmpty {
            Text("No songs to play yet.")
        } else {
            let count = estimate.songs.count
            let duration = program.stopAfter.map { min(estimate.duration, TimeInterval($0 * 60)) } ?? estimate.duration
            Text(count == 1 ? String(localized: "About 1 song · \(ProgramFormat.duration(duration))") : String(localized: "About \(count) songs · \(ProgramFormat.duration(duration))"))
        }
    }

    private var sleepCard: some View {
        HStack(alignment: .top, spacing: 12) {
            StepIcon(symbol: "moon.zzz.fill", color: .indigo)
            TokenFlow {
                Text("Stop playback after", comment: "Program: Stop playback after [30 min]")
                Menu {
                    Picker("Stop After", selection: $program.stopAfter.animation(.smooth)) {
                        Text("Never", comment: "Program: playback never stops").tag(Int?.none)
                        ForEach([5, 10, 15, 20, 30, 45, 60, 90, 120], id: \.self) { minutes in
                            Text(ProgramFormat.minutes(minutes)).tag(Int?.some(minutes))
                        }
                    }
                } label: {
                    ProgramToken(text: program.stopAfter.map(ProgramFormat.minutes) ?? String(localized: "the last song"), tint: .indigo)
                }
                if program.stopAfter != nil {
                    Menu {
                        Picker("Ending", selection: $program.fadesOut.animation(.smooth)) {
                            Text("Fading Out").tag(true)
                            Text("At Once").tag(false)
                        }
                    } label: {
                        ProgramToken(text: program.fadesOut ? String(localized: "fading out") : String(localized: "at once"), tint: .indigo)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 3)
        }
        .padding(.vertical, 6)
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Button {
                nameFocused = false
                showsActions = true
            } label: {
                Label("Add Action", systemImage: "plus")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .disabled(isGenerating)

            Button {
                play()
            } label: {
                Image(systemName: "play.fill")
                    .font(.headline)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .disabled(estimate.songs.isEmpty || isGenerating)
            .accessibilityLabel("Play")
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    // MARK: Actions

    private func duplicate(_ step: ProgramStep) {
        guard let index = program.steps.firstIndex(where: { $0.id == step.id }) else { return }
        var copy = step
        copy.id = UUID()
        withAnimation(.smooth) { program.steps.insert(copy, at: index + 1) }
    }

    private func remove(_ step: ProgramStep) {
        withAnimation(.smooth) { program.steps.removeAll { $0.id == step.id } }
    }

    private func normalized() -> PlaybackProgram {
        var saved = program
        saved.name = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if saved.name.isEmpty { saved.name = String(localized: "My Program") }
        return saved
    }

    private func save() {
        ProgramStore.shared.save(normalized())
    }

    private func play() {
        let saved = normalized()
        if !saved.steps.isEmpty { ProgramStore.shared.save(saved) }
        if runner.run(saved, library: libraryVM, player: playerVM) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            close()
        }
    }

    private func close() {
        generation?.cancel()
        dismiss()
    }

    /// Mistral's steps come in one by one, as it writes them.
    private func generate(_ description: String) {
        generation?.cancel()
        let previous = program.steps
        let keepsLook = !program.name.trimmingCharacters(in: .whitespaces).isEmpty
        withAnimation(.smooth) {
            program.steps = []
            isGenerating = true
        }
        generation = Task {
            do {
                let stream = try ProgramGenerator.stream(description, library: libraryVM)
                for try await event in stream {
                    switch event {
                    case let .header(header):
                        withAnimation(.smooth(duration: 0.5)) {
                            if !keepsLook {
                                if let name = header.name { program.name = name }
                                if let symbol = header.symbol { program.symbol = symbol }
                                if let palette = header.palette { program.palette = palette }
                            }
                            if let stopAfter = header.stopAfter { program.stopAfter = stopAfter }
                            if let fades = header.fadesOut { program.fadesOut = fades }
                        }
                    case let .step(step):
                        withAnimation(.spring(duration: 0.5, bounce: 0.25)) { program.steps.append(step) }
                        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                    }
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled {
                    if program.steps.isEmpty { program.steps = previous }
                    generationError = error.localizedDescription
                }
            }
            withAnimation(.smooth) { isGenerating = false }
        }
    }
}

// MARK: - Describe

private struct ProgramDescribeSheet: View {
    let replaces: Bool
    let onCreate: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    private struct Idea: Identifiable {
        let id = UUID()
        let symbol: String
        let title: String
        let prompt: String
    }

    private var ideas: [Idea] {
        [
            Idea(symbol: "figure.run", title: String(localized: "Workout"),
                 prompt: String(localized: "A workout: two calm songs to warm up, then my most energetic songs shuffled, then the rest of my library.")),
            Idea(symbol: "moon.zzz.fill", title: String(localized: "Sleep"),
                 prompt: String(localized: "To fall asleep: my calmest songs, softly, and stop after 30 minutes with a fade.")),
            Idea(symbol: "brain.head.profile", title: String(localized: "Focus"),
                 prompt: String(localized: "An hour to focus: calm albums played in order, then calm songs shuffled.")),
            Idea(symbol: "car.fill", title: String(localized: "Commute"),
                 prompt: String(localized: "My commute, about 25 minutes: songs I haven’t heard in a while, then recent additions.")),
            Idea(symbol: "party.popper.fill", title: String(localized: "Party"),
                 prompt: String(localized: "A party: my most played songs shuffled, then upbeat genres for two hours."))
        ]
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                TextField("Describe the moment, the music, how long…", text: $text, axis: .vertical)
                    .lineLimit(4...8)
                    .focused($focused)
                    .padding(14)
                    .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                VStack(alignment: .leading, spacing: 10) {
                    Text("Ideas")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(ideas) { idea in
                                Button {
                                    withAnimation(.smooth) { text = idea.prompt }
                                } label: {
                                    Label(idea.title, systemImage: idea.symbol)
                                        .font(.subheadline.weight(.medium))
                                }
                                .buttonStyle(.glass)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()
                }

                Text(replaces
                     ? "\(AIProvider.current.name) picks from your library and writes the actions. They replace the current ones."
                     : "\(AIProvider.current.name) picks from your library and writes the actions. You can change them afterwards.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(20)
            .navigationTitle("Describe a Program")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", systemImage: "sparkles", role: .confirm) {
                        let description = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        dismiss()
                        onCreate(description)
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Action library

private struct ProgramActionLibrary: View {
    let onAdd: (ProgramStep) -> Void
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @State private var search = ""

    private static let sources: [ProgramStep.Kind] = [.song, .album, .artist, .genre, .playlist, .decade]

    var body: some View {
        NavigationStack {
            List {
                if search.isEmpty {
                    Section("Play From") {
                        ForEach(Self.sources) { kind in
                            NavigationLink {
                                ProgramSourcePicker(kind: kind, onPick: add)
                            } label: {
                                ActionRow(symbol: kind.symbol, color: kind.color, title: kind.title, summary: kind.summary)
                            }
                        }
                    }
                    Section("Smart Picks") {
                        ForEach(ProgramStep.offeredSelections) { selection in
                            Button {
                                var step = ProgramStep(kind: .selection)
                                step.selection = selection
                                add(step)
                            } label: {
                                ActionRow(symbol: selection.symbol, color: ProgramStep.Kind.selection.color, title: selection.title, summary: selection.summary)
                            }
                        }
                    }
                    Section {
                        Button {
                            add(ProgramStep(kind: .library))
                        } label: {
                            ActionRow(symbol: ProgramStep.Kind.library.symbol, color: ProgramStep.Kind.library.color,
                                      title: ProgramStep.Kind.library.title, summary: ProgramStep.Kind.library.summary)
                        }
                    } header: {
                        Text("To Keep Going")
                    } footer: {
                        Text("Put it last: the rest of your library plays after the other actions.")
                    }
                } else {
                    ProgramSourceResults(search: search, onPick: add)
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Songs, Albums, Artists…")
            .navigationTitle("Add Action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { dismiss() }
                }
            }
        }
    }

    private func add(_ step: ProgramStep) {
        onAdd(step)
        dismiss()
    }
}

private struct ActionRow: View {
    let symbol: String
    let color: Color
    let title: String
    let summary: String

    var body: some View {
        HStack(spacing: 14) {
            StepIcon(symbol: symbol, color: color, side: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.primary)
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Sources

/// Every kind of source matching a search, to add one in a tap.
private struct ProgramSourceResults: View {
    let search: String
    let onPick: (ProgramStep) -> Void
    @EnvironmentObject private var libraryVM: LibraryViewModel

    var body: some View {
        let artists = libraryVM.artists.filter { $0.name.localizedStandardContains(search) }.prefix(5)
        let albums = libraryVM.albums.filter { !$0.isSingle && ($0.title.localizedStandardContains(search) || $0.artist.localizedStandardContains(search)) }.prefix(5)
        let songs = libraryVM.songs.filter { $0.title.localizedStandardContains(search) }.prefix(6)
        let playlists = libraryVM.playlists.filter { $0.name.localizedStandardContains(search) }.prefix(5)
        let genres = libraryVM.genres.filter { $0.name.localizedStandardContains(search) }.prefix(4)

        if artists.isEmpty, albums.isEmpty, songs.isEmpty, playlists.isEmpty, genres.isEmpty {
            ContentUnavailableView.search(text: search)
                .listRowBackground(Color.clear)
        }
        if !artists.isEmpty {
            Section("Artists") {
                ForEach(Array(artists), id: \.name) { artist in
                    SourceRow(title: artist.name.artistDisplay, subtitle: ProgramSourcePicker.songCount(artist.songs.count)) {
                        ArtistAvatarView(artistName: artist.name, songs: artist.songs, size: 44)
                    } action: {
                        var step = ProgramStep(kind: .artist)
                        step.name = artist.name
                        onPick(step)
                    }
                }
            }
        }
        if !albums.isEmpty {
            Section("Albums") {
                ForEach(Array(albums), id: \.id) { album in
                    SourceRow(title: album.title.titleDisplay, subtitle: album.artist.artistDisplay) {
                        ArtworkImage(source: album.artworkSource, cornerRadius: 6, points: 44)
                    } action: {
                        var step = ProgramStep(kind: .album)
                        step.album = album.id
                        onPick(step)
                    }
                }
            }
        }
        if !songs.isEmpty {
            Section("Songs") {
                ForEach(Array(songs)) { song in
                    SourceRow(title: song.title.titleDisplay, subtitle: song.artist.artistDisplay) {
                        ArtworkImage(source: song.artworkSource, cornerRadius: 6, points: 44)
                    } action: {
                        var step = ProgramStep(kind: .song)
                        step.songID = song.id
                        onPick(step)
                    }
                }
            }
        }
        if !playlists.isEmpty {
            Section("Playlists") {
                ForEach(Array(playlists)) { playlist in
                    SourceRow(title: playlist.name, subtitle: PlaylistListView.detail(for: playlist)) {
                        ArtworkImage(source: libraryVM.playlistArtwork(playlist), cornerRadius: 6, points: 44, placeholderSymbol: "music.note.list")
                    } action: {
                        var step = ProgramStep(kind: .playlist)
                        step.playlistID = playlist.id
                        onPick(step)
                    }
                }
            }
        }
        if !genres.isEmpty {
            Section("Genres") {
                ForEach(Array(genres), id: \.name) { genre in
                    SourceRow(title: genre.name, subtitle: ProgramSourcePicker.songCount(genre.songs.count)) {
                        StepIcon(symbol: "guitars.fill", color: ProgramStep.Kind.genre.color, side: 44)
                    } action: {
                        var step = ProgramStep(kind: .genre)
                        step.name = genre.name
                        onPick(step)
                    }
                }
            }
        }
    }
}

private struct SourceRow<Thumbnail: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let thumbnail: () -> Thumbnail
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                thumbnail()
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// Picks one source of a kind: a song, an album, an artist…
struct ProgramSourcePicker: View {
    let kind: ProgramStep.Kind
    let onPick: (ProgramStep) -> Void
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @State private var search = ""

    static func songCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 song") : String(localized: "\(count) songs")
    }

    var body: some View {
        List {
            content
        }
        .listStyle(.plain)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
        .navigationTitle(kind.pickerTitle)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func matches(_ text: String) -> Bool {
        search.isEmpty || text.localizedStandardContains(search)
    }

    private func pick(_ configure: (inout ProgramStep) -> Void) {
        var step = ProgramStep(kind: kind)
        configure(&step)
        onPick(step)
    }

    @ViewBuilder private var content: some View {
        switch kind {
        case .song:
            ForEach(libraryVM.songs.filter { matches($0.title) || matches($0.artist) }) { song in
                SourceRow(title: song.title.titleDisplay, subtitle: song.artist.artistDisplay) {
                    ArtworkImage(source: song.artworkSource, cornerRadius: 6, points: 44)
                } action: { pick { $0.songID = song.id } }
            }
        case .album:
            ForEach(libraryVM.albums.filter { !$0.isSingle && (matches($0.title) || matches($0.artist)) }, id: \.id) { album in
                SourceRow(title: album.title.titleDisplay, subtitle: album.artist.artistDisplay) {
                    ArtworkImage(source: album.artworkSource, cornerRadius: 6, points: 44)
                } action: { pick { $0.album = album.id } }
            }
        case .artist:
            ForEach(libraryVM.artists.filter { matches($0.name) }, id: \.name) { artist in
                SourceRow(title: artist.name.artistDisplay, subtitle: Self.songCount(artist.songs.count)) {
                    ArtistAvatarView(artistName: artist.name, songs: artist.songs, size: 44)
                } action: { pick { $0.name = artist.name } }
            }
        case .genre:
            ForEach(libraryVM.genres.filter { matches($0.name) }, id: \.name) { genre in
                SourceRow(title: genre.name, subtitle: Self.songCount(genre.songs.count)) {
                    StepIcon(symbol: "guitars.fill", color: kind.color, side: 44)
                } action: { pick { $0.name = genre.name } }
            }
        case .playlist:
            ForEach(libraryVM.playlists.filter { matches($0.name) }) { playlist in
                SourceRow(title: playlist.name, subtitle: PlaylistListView.detail(for: playlist)) {
                    ArtworkImage(source: libraryVM.playlistArtwork(playlist), cornerRadius: 6, points: 44, placeholderSymbol: "music.note.list")
                } action: { pick { $0.playlistID = playlist.id } }
            }
        case .decade:
            ForEach(decades.filter { matches(AutolistRules.decadeTitle($0.decade)) }, id: \.decade) { entry in
                SourceRow(title: AutolistRules.decadeTitle(entry.decade), subtitle: Self.songCount(entry.count)) {
                    StepIcon(symbol: "calendar", color: kind.color, side: 44)
                } action: { pick { $0.decade = entry.decade } }
            }
        case .selection, .library:
            EmptyView()
        }
    }

    private var decades: [(decade: Int, count: Int)] {
        var counts: [Int: Int] = [:]
        for song in libraryVM.songs where song.year > 1900 {
            counts[song.year / 10 * 10, default: 0] += 1
        }
        return counts.sorted { $0.key > $1.key }.map { (decade: $0.key, count: $0.value) }
    }
}

// MARK: - What plays

/// What a step plays from its source: what's checked plays, what's
/// unchecked is left out at every run ("this album, except that song").
struct ProgramExclusionPicker: View {
    enum Category: Hashable, CaseIterable {
        case artists, albums, songs, genres

        var title: String {
            switch self {
            case .artists: String(localized: "Artists")
            case .albums: String(localized: "Albums")
            case .songs: String(localized: "Songs")
            case .genres: String(localized: "Genres")
            }
        }
    }

    private enum Thumbnail {
        case artwork(ArtworkSource?)
        case artist(String, [Song])
        case genre
    }

    private struct Item: Identifiable {
        let exclusion: ProgramStep.Exclusion
        let title: String
        let subtitle: String
        let thumbnail: Thumbnail
        var id: ProgramStep.Exclusion { exclusion }
    }

    @Binding var step: ProgramStep
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @State private var category: Category
    @State private var search = ""
    @State private var items: [Category: [Item]] = [:]
    @State private var isLoading = true

    init(step: Binding<ProgramStep>) {
        _step = step
        let categories = Self.categories(for: step.wrappedValue.kind)
        let kind = step.wrappedValue.kind
        _category = State(initialValue: kind == .album || kind == .artist ? .songs : categories.first ?? .songs)
    }

    static func categories(for kind: ProgramStep.Kind) -> [Category] {
        switch kind {
        case .song: []
        case .album: [.songs]
        case .artist: [.albums, .songs]
        case .genre: [.artists, .albums, .songs]
        case .playlist, .decade, .selection, .library: [.artists, .albums, .songs, .genres]
        }
    }

    private var categories: [Category] { Self.categories(for: step.kind) }
    private var tint: Color { step.kind.color }

    private var shown: [Item] {
        let all = items[category] ?? []
        guard !search.isEmpty else { return all }
        return all.filter { $0.title.localizedStandardContains(search) || $0.subtitle.localizedStandardContains(search) }
    }

    /// What's left out, in the order it was, wherever it's listed.
    private var leftOutItems: [Item] {
        step.leftOut.map { exclusion in
            items[exclusion.category]?.first { $0.exclusion == exclusion }
                ?? Item(exclusion: exclusion, title: exclusion.name(in: libraryVM), subtitle: "", thumbnail: placeholderThumbnail(exclusion))
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if search.isEmpty, !step.leftOut.isEmpty {
                    Section {
                        ForEach(leftOutItems) { row($0) }
                    } header: {
                        HStack {
                            Text("Left Out")
                            Spacer()
                            Button("Include All") {
                                withAnimation(.smooth) { step.leftOut = [] }
                            }
                            .font(.subheadline.weight(.medium))
                            .textCase(nil)
                            .buttonStyle(.borderless)
                        }
                    }
                }
                Section {
                    if isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                    } else if shown.isEmpty, !search.isEmpty {
                        ContentUnavailableView.search(text: search)
                            .listRowBackground(Color.clear)
                    }
                    ForEach(shown) { row($0) }
                } header: {
                    if categories.count > 1, search.isEmpty { Text(category.title) }
                } footer: {
                    if !isLoading, search.isEmpty {
                        Text("Unchecked ones are left out every time the program plays.")
                    }
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
            .safeAreaBar(edge: .top) {
                if categories.count > 1 {
                    GlassSegmentedPicker("Show", options: categories, selection: $category.animation(.smooth), title: \.title)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle("Choose What Plays")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
                }
            }
            .task {
                let pool = ProgramResolver.sourceSongs(for: step, library: libraryVM)
                let built = build(from: pool)
                withAnimation(.smooth) {
                    items = built
                    isLoading = false
                }
            }
        }
    }

    private func row(_ item: Item) -> some View {
        let plays = !step.leftOut.contains(item.exclusion)
        return Button {
            toggle(item.exclusion)
        } label: {
            HStack(spacing: 12) {
                thumbnail(item.thumbnail)
                    .frame(width: 44, height: 44)
                    .opacity(plays ? 1 : 0.45)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .foregroundStyle(plays ? .primary : .secondary)
                        .lineLimit(1)
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: plays ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(plays ? AnyShapeStyle(tint) : AnyShapeStyle(.tertiary))
                    .contentTransition(.symbolEffect(.replace))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(plays ? .isSelected : [])
    }

    @ViewBuilder private func thumbnail(_ thumbnail: Thumbnail) -> some View {
        switch thumbnail {
        case let .artwork(source):
            ArtworkImage(source: source, cornerRadius: 6, points: 44)
        case let .artist(name, songs):
            ArtistAvatarView(artistName: name, songs: songs, size: 44)
        case .genre:
            StepIcon(symbol: ProgramStep.Kind.genre.symbol, color: ProgramStep.Kind.genre.color, side: 44)
        }
    }

    private func placeholderThumbnail(_ exclusion: ProgramStep.Exclusion) -> Thumbnail {
        switch exclusion {
        case .song, .album: .artwork(nil)
        case let .artist(name): .artist(name, libraryVM.artist(named: name)?.songs ?? [])
        case .genre: .genre
        }
    }

    private func toggle(_ exclusion: ProgramStep.Exclusion) {
        withAnimation(.smooth) {
            if let index = step.leftOut.firstIndex(of: exclusion) {
                step.leftOut.remove(at: index)
            } else {
                step.leftOut.append(exclusion)
            }
        }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    private func build(from pool: [Song]) -> [Category: [Item]] {
        let ids = Set(pool.map(\.id))
        let inPool: (Song) -> Bool = { ids.contains($0.id) }
        var result: [Category: [Item]] = [:]
        for category in categories {
            switch category {
            case .songs:
                let songs = step.kind == .album ? pool : pool.sorted { $0.title.libraryCompare($1.title) == .orderedAscending }
                result[.songs] = songs.map { song in
                    // One artist's songs: their album tells them apart.
                    let detail = step.kind == .artist && !song.album.isEmpty ? song.album : song.artist
                    return Item(exclusion: .song(song.id), title: song.title.titleDisplay, subtitle: detail, thumbnail: .artwork(song.artworkSource))
                }
            case .albums:
                let albums = libraryVM.albums.filter { !$0.isSingle && $0.songs.contains(where: inPool) }
                let sorted = step.kind == .artist
                    ? albums.sorted { ($0.year, $0.title) < ($1.year, $1.title) }
                    : albums.sorted { $0.title.libraryCompare($1.title) == .orderedAscending }
                result[.albums] = sorted.map { album in
                    let detail = step.kind == .artist && album.year > 0 ? String(album.year) : album.artist
                    return Item(exclusion: .album(album.id), title: album.title.titleDisplay, subtitle: detail, thumbnail: .artwork(album.artworkSource))
                }
            case .artists:
                result[.artists] = libraryVM.artists
                    .compactMap { artist -> (Artist, Int)? in
                        let count = artist.songs.count(where: inPool)
                        return count > 0 ? (artist, count) : nil
                    }
                    .sorted { $0.0.name.libraryCompare($1.0.name) == .orderedAscending }
                    .map { artist, count in
                        Item(exclusion: .artist(artist.name), title: artist.name.artistDisplay, subtitle: ProgramSourcePicker.songCount(count), thumbnail: .artist(artist.name, artist.songs))
                    }
            case .genres:
                result[.genres] = libraryVM.genres
                    .compactMap { genre -> (Genre, Int)? in
                        let count = genre.songs.count(where: inPool)
                        return count > 0 ? (genre, count) : nil
                    }
                    .sorted { $0.0.name.libraryCompare($1.0.name) == .orderedAscending }
                    .map { genre, count in
                        Item(exclusion: .genre(genre.name), title: genre.name, subtitle: ProgramSourcePicker.songCount(count), thumbnail: .genre)
                    }
            }
        }
        return result
    }
}

// MARK: - Icon

private struct ProgramIconPicker: View {
    @Binding var symbol: String
    @Binding var palette: CoverPalette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 26) {
                    ProgramGlyph(symbol: symbol, palette: palette, side: 96)
                        .shadow(color: palette.colors.end.color.opacity(0.4), radius: 16, y: 8)
                        .padding(.top, 6)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 8), spacing: 12) {
                        ForEach(CoverPalette.allCases) { option in
                            Button {
                                withAnimation(.smooth) { palette = option }
                            } label: {
                                Circle()
                                    .fill(option.programGradient)
                                    .aspectRatio(1, contentMode: .fit)
                                    .padding(4)
                                    .overlay {
                                        Circle().strokeBorder(Color.primary.opacity(option == palette ? 0.85 : 0), lineWidth: 2.5)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.title)
                            .accessibilityAddTraits(option == palette ? .isSelected : [])
                        }
                    }

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6), spacing: 12) {
                        ForEach(ProgramGenerator.symbols, id: \.self) { option in
                            Button {
                                withAnimation(.smooth) { symbol = option }
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(palette.programGradient)
                                        .opacity(option == symbol ? 1 : 0)
                                        .scaleEffect(option == symbol ? 1 : 0.6)
                                    Image(systemName: option)
                                        .font(.system(size: 21, weight: .medium))
                                        .foregroundStyle(option == symbol ? Color.white : Color.primary)
                                }
                                .frame(width: 50, height: 50)
                                .frame(maxWidth: .infinity)
                                .contentShape(.circle)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(20)
            }
            .navigationTitle("Icon")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", role: .confirm) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
