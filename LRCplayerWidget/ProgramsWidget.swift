import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Configuration

/// Which Programs the widget shows: one on the small widget, a few on the
/// others. Left empty, the first ones on the Playlists page.
struct ProgramsWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Programs"
    static let description = IntentDescription("Plays, pauses and stops your programs.")

    @Parameter(title: "Program")
    var program: ProgramEntity?

    @Parameter(title: "Programs", size: [.systemMedium: 4, .systemLarge: 8])
    var programs: [ProgramEntity]?

    static var parameterSummary: some ParameterSummary {
        When(widgetFamily: .equalTo, .systemSmall) {
            Summary {
                \.$program
            }
        } otherwise: {
            Summary {
                \.$programs
            }
        }
    }
}

// MARK: - Timeline

struct ProgramsEntry: TimelineEntry {
    let date: Date
    let programs: [WidgetProgram]
    /// Whether the app has any Program at all.
    let hasPrograms: Bool
    /// Rows or tiles, set in the app's Settings.
    var layout = ProgramsWidgetLayout.list
}

struct ProgramsProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ProgramsEntry {
        let layout = ProgramsWidgetLayout.current
        return ProgramsEntry(date: .now, programs: Array(WidgetProgramsStore.read().prefix(Self.slots(context.family, layout: layout))),
                             hasPrograms: true, layout: layout)
    }

    func snapshot(for configuration: ProgramsWidgetIntent, in context: Context) async -> ProgramsEntry {
        entry(for: configuration, family: context.family)
    }

    func timeline(for configuration: ProgramsWidgetIntent, in context: Context) async -> Timeline<ProgramsEntry> {
        // The app reloads it whenever a Program changes, starts or stops.
        Timeline(entries: [entry(for: configuration, family: context.family)], policy: .never)
    }

    private func entry(for configuration: ProgramsWidgetIntent, family: WidgetFamily) -> ProgramsEntry {
        let all = WidgetProgramsStore.read()
        let layout = ProgramsWidgetLayout.current
        let slots = Self.slots(family, layout: layout)
        // The picked ones as the app last wrote them: renamed, or playing.
        let picked = family == .systemSmall
            ? [configuration.program].compactMap { $0 }
            : configuration.programs ?? []
        var shown = picked.compactMap { pick in all.first { $0.id == pick.id } }
        if picked.isEmpty { shown = Array(all.prefix(slots)) }
        return ProgramsEntry(date: .now, programs: Array(shown.prefix(slots)), hasPrograms: !all.isEmpty, layout: layout)
    }

    /// Three rows or two by two on the medium widget; six rows or four
    /// rows of two on the large.
    static func slots(_ family: WidgetFamily, layout: ProgramsWidgetLayout) -> Int {
        switch family {
        case .systemSmall: 1
        case .systemLarge: layout == .grid ? 8 : 6
        default: layout == .grid ? 4 : 3
        }
    }
}

struct ProgramsWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetKind.programs, intent: ProgramsWidgetIntent.self, provider: ProgramsProvider()) { entry in
            ProgramsWidgetView(entry: entry)
        }
        .configurationDisplayName("Programs")
        .description("Plays, pauses and stops your programs. Touch and hold the widget to choose which ones it shows.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

// MARK: - Views

struct ProgramsWidgetView: View {
    let entry: ProgramsEntry

    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if entry.programs.isEmpty {
                EmptyPrograms(hasPrograms: entry.hasPrograms, isSmall: family == .systemSmall)
            } else if family == .systemSmall, let program = entry.programs.first {
                ProgramCard(program: program)
            } else if entry.layout == .grid {
                ProgramGrid(programs: entry.programs, slots: ProgramsProvider.slots(family, layout: .grid))
            } else {
                ProgramList(programs: entry.programs, slots: ProgramsProvider.slots(family, layout: .list))
            }
        }
        .animation(.smooth, value: entry.programs)
    }
}

/// The small widget: the Program's tile, the whole widget.
private struct ProgramCard: View {
    let program: WidgetProgram

    var body: some View {
        ProgramTileContent(program: program, metrics: .card)
            .padding(TileMetrics.card.padding)
            .overlay(alignment: .topTrailing) {
                ProgramControls(program: program, side: TileMetrics.card.buttonSide)
                    .padding(TileMetrics.card.padding)
            }
            .containerBackground(for: .widget) {
                TileBackground(program: program)
            }
            .widgetURL(ProgramWidgetLink.edit(program.id))
    }
}

/// The medium and large widgets: the Playlists page's rows, from edge to
/// edge. Fewer than it holds, they share the room.
private struct ProgramList: View {
    let programs: [WidgetProgram]
    let slots: Int

    var body: some View {
        GeometryReader { proxy in
            let rows = programs.count + (programs.count < slots ? 1 : 0)
            let height = (proxy.size.height - ProgramSeam.width * CGFloat(rows - 1)) / CGFloat(rows)
            let buttonSide = min(40, (height - 18).rounded())
            VStack(spacing: ProgramSeam.width) {
                ForEach(programs) { program in
                    ProgramRow(program: program, buttonSide: buttonSide)
                        .frame(height: height)
                }
                // Room left: a new one.
                if programs.count < slots {
                    NewProgramRow()
                        .frame(height: height)
                }
            }
            .overlay {
                ProgramEdges(tiles: programs.indices.map { index in
                    ProgramEdges.Tile(frame: CGRect(x: 0, y: CGFloat(index) * (height + ProgramSeam.width),
                                                    width: proxy.size.width, height: height),
                                      state: programs[index].state)
                }, size: proxy.size)
            }
        }
        .containerBackground(for: .widget) {
            WidgetPageBackground()
        }
    }
}

private struct ProgramRow: View {
    let program: WidgetProgram
    let buttonSide: CGFloat

    var body: some View {
        Link(destination: ProgramWidgetLink.edit(program.id)) {
            HStack(spacing: 14) {
                Image(systemName: program.symbol)
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(program.name)
                        .font(.headline)
                        .lineLimit(1)
                    if program.hasSubtitle {
                        ProgramSubtitle(program: program)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                    }
                }
                // Clear of the buttons.
                Spacer(minLength: (program.state == .idle ? buttonSide : buttonSide * 2.2) + 16)
            }
            .foregroundStyle(.white)
            .padding(.leading, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background { TileBackground(program: program, shade: .trailing) }
            .clipped()
        }
        // Over the link, so a tap on them isn't one on the row.
        .overlay(alignment: .trailing) {
            ProgramControls(program: program, side: buttonSide)
                .padding(.trailing, 12)
        }
    }
}

/// A new Program, in the place of a row still free.
private struct NewProgramRow: View {
    var body: some View {
        Link(destination: ProgramWidgetLink.new) {
            HStack(spacing: 14) {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 28)
                Text("New Program")
                    .font(.headline)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.primary.opacity(0.5))
            .padding(.leading, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.07))
        }
    }
}

/// The medium and large widgets: two tiles a row, from edge to edge. Fewer
/// than it holds, they share the room; one left alone takes its row.
private struct ProgramGrid: View {
    let programs: [WidgetProgram]
    let slots: Int

    private enum Cell: Identifiable {
        case program(WidgetProgram)
        case new

        var id: String {
            switch self {
            case let .program(program): program.id.uuidString
            case .new: "new"
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let cells = programs.map(Cell.program) + (programs.count < slots ? [Cell.new] : [])
            let rows = stride(from: 0, to: cells.count, by: 2).map { Array(cells[$0 ..< min($0 + 2, cells.count)]) }
            let seam = ProgramSeam.width
            let height = (proxy.size.height - seam * CGFloat(rows.count - 1)) / CGFloat(rows.count)
            let metrics = TileMetrics(height: height)
            VStack(spacing: seam) {
                ForEach(rows, id: \.first?.id) { row in
                    HStack(spacing: seam) {
                        ForEach(row) { cell in
                            switch cell {
                            case let .program(program): ProgramTile(program: program, metrics: metrics)
                            case .new: NewProgramTile(metrics: metrics)
                            }
                        }
                        .frame(width: (proxy.size.width - seam * CGFloat(row.count - 1)) / CGFloat(row.count))
                    }
                    .frame(height: height)
                }
            }
            .overlay {
                ProgramEdges(tiles: rows.indices.flatMap { rowIndex in
                    let row = rows[rowIndex]
                    let width = (proxy.size.width - seam * CGFloat(row.count - 1)) / CGFloat(row.count)
                    return row.indices.compactMap { column -> ProgramEdges.Tile? in
                        guard case let .program(program) = row[column] else { return nil }
                        return ProgramEdges.Tile(frame: CGRect(x: CGFloat(column) * (width + seam), y: CGFloat(rowIndex) * (height + seam),
                                                               width: width, height: height),
                                                 state: program.state)
                    }
                }, size: proxy.size)
            }
        }
        .containerBackground(for: .widget) {
            WidgetPageBackground()
        }
    }
}

private struct ProgramTile: View {
    let program: WidgetProgram
    let metrics: TileMetrics

    var body: some View {
        Link(destination: ProgramWidgetLink.edit(program.id)) {
            ProgramTileContent(program: program, metrics: metrics)
                .padding(metrics.padding)
                .background { TileBackground(program: program) }
                .clipped()
        }
        // Over the link, so a tap on them isn't one on the tile.
        .overlay(alignment: .topTrailing) {
            ProgramControls(program: program, side: metrics.buttonSide)
                .padding(metrics.padding)
        }
    }
}

/// A tile's buttons and type, after its height: the small widget's, or
/// smaller the more rows share the widget.
private struct TileMetrics {
    let buttonSide: CGFloat
    let padding: CGFloat
    let nameSize: CGFloat
    let subtitleSize: CGFloat
    /// The name's, and what it plays's.
    let lines: Int

    static let card = TileMetrics(buttonSide: 36, padding: 14, nameSize: 15, subtitleSize: 12, lines: 2)

    init(buttonSide: CGFloat, padding: CGFloat, nameSize: CGFloat, subtitleSize: CGFloat, lines: Int) {
        self.buttonSide = buttonSide
        self.padding = padding
        self.nameSize = nameSize
        self.subtitleSize = subtitleSize
        self.lines = lines
    }

    init(height: CGFloat) {
        switch height {
        case 136...: self = .card
        case 88...: self.init(buttonSide: 30, padding: 12, nameSize: 15, subtitleSize: 12, lines: 1)
        default: self.init(buttonSide: 26, padding: 10, nameSize: 14, subtitleSize: 11, lines: 1)
        }
    }
}

/// The symbol, then the name and what it plays at the bottom: the
/// buttons go over the top right corner.
private struct ProgramTileContent: View {
    let program: WidgetProgram
    let metrics: TileMetrics

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(systemName: program.symbol)
                .font(.system(size: metrics.buttonSide * 0.62, weight: .semibold))
                .frame(height: metrics.buttonSide)
            Spacer(minLength: 0)
            Text(program.name)
                .font(.system(size: metrics.nameSize, weight: .semibold))
                .lineLimit(program.hasSubtitle ? metrics.lines : 2)
            if program.hasSubtitle {
                ProgramSubtitle(program: program)
                    .font(.system(size: metrics.subtitleSize, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(metrics.lines)
                    .padding(.top, 1)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A new Program, in the place of a tile still free.
private struct NewProgramTile: View {
    let metrics: TileMetrics

    var body: some View {
        Link(destination: ProgramWidgetLink.new) {
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "plus")
                    .font(.system(size: metrics.buttonSide * 0.62, weight: .semibold))
                    .frame(height: metrics.buttonSide)
                Spacer(minLength: 0)
                Text("New Program")
                    .font(.system(size: metrics.nameSize, weight: .semibold))
                    .lineLimit(2)
            }
            .foregroundStyle(Color.primary.opacity(0.5))
            .padding(metrics.padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.primary.opacity(0.07))
        }
    }
}

/// The line between two rows or tiles.
private enum ProgramSeam {
    static let width: CGFloat = 1
}

/// The app's tile edge, bright while it plays, faint set aside, along each
/// tile's own edges: round in the widget's corners, as they are, and
/// straight where two tiles meet.
private struct ProgramEdges: View {
    struct Tile {
        /// In the widget.
        let frame: CGRect
        let state: WidgetProgram.State
    }

    let tiles: [Tile]
    /// The widget's.
    let size: CGSize

    private static let inset: CGFloat = 2
    private static let width: CGFloat = 2

    var body: some View {
        ZStack {
            ForEach(tiles.indices, id: \.self) { index in
                if tiles[index].state != .idle {
                    edge(around: tiles[index].frame)
                        .opacity(tiles[index].state.strokeOpacity)
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// The widget's own outline, inset, where the tile runs along it; a
    /// straight line where it doesn't.
    private func edge(around frame: CGRect) -> some View {
        let inner = frame.insetBy(dx: Self.inset, dy: Self.inset), line = Self.width
        return ZStack {
            ContainerRelativeShape()
                .inset(by: Self.inset)
                .strokeBorder(.white, lineWidth: line)
            Path { path in
                if frame.minX > 0.5 { path.addRect(CGRect(x: inner.minX, y: inner.minY, width: line, height: inner.height)) }
                if frame.maxX < size.width - 0.5 { path.addRect(CGRect(x: inner.maxX - line, y: inner.minY, width: line, height: inner.height)) }
                if frame.minY > 0.5 { path.addRect(CGRect(x: inner.minX, y: inner.minY, width: inner.width, height: line)) }
                if frame.maxY < size.height - 0.5 { path.addRect(CGRect(x: inner.minX, y: inner.maxY - line, width: inner.width, height: line)) }
            }
            .fill(.white)
        }
        .mask { Path(inner) }
        .compositingGroup()
    }
}

/// Play, or Pause and Stop while it runs: the tile's buttons, played by the app.
private struct ProgramControls: View {
    let program: WidgetProgram
    let side: CGFloat

    var body: some View {
        HStack(spacing: side * 0.2) {
            switch program.state {
            case .idle:
                control("play.fill", intent: PlayProgramIntent(program: program.entity), label: Text("Play \(program.name)"))
            case .playing:
                control("pause.fill", intent: PauseProgramIntent(), label: Text("Pause"))
                control("xmark", intent: StopProgramIntent(program: program.entity), label: Text("Stop"))
            case .paused:
                control("play.fill", intent: PlayProgramIntent(program: program.entity), label: Text("Resume"))
                control("xmark", intent: StopProgramIntent(program: program.entity), label: Text("Stop"))
            }
        }
    }

    private func control(_ symbol: String, intent: some AppIntent, label: Text) -> some View {
        Button(intent: intent) {
            Image(systemName: symbol)
                .font(.system(size: side * 0.36, weight: .bold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: side, height: side)
                .background { GlassCircle() }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The app's glass buttons, which widgets can't draw: a light fill, and an
/// edge that catches the light at the top.
private struct GlassCircle: View {
    var body: some View {
        Circle()
            .fill(.white.opacity(0.18))
            .overlay {
                Circle().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.06), .white.opacity(0.18)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.8
                )
            }
    }
}

private struct TileBackground: View {
    let program: WidgetProgram
    /// Where it darkens: the bottom of a tile, the end of a row.
    var shade = UnitPoint.bottom

    var body: some View {
        ZStack {
            program.gradient
            LinearGradient(colors: [.clear, .black.opacity(0.16)],
                           startPoint: shade == .trailing ? .leading : .top, endPoint: shade)
        }
    }
}

private struct ProgramSubtitle: View {
    let program: WidgetProgram

    var body: some View {
        switch program.state {
        case .playing where program.statusText != nil:
            if let stopsAt = program.stopsAt {
                Text("\(Image(systemName: "waveform")) \(program.statusText ?? "") · \(Image(systemName: "moon.fill")) \(stopsAt, style: .time)")
            } else {
                Text("\(Image(systemName: "waveform")) \(program.statusText ?? "")")
            }
        case .paused:
            Text("\(Image(systemName: "pause.fill")) \(program.statusText ?? "")")
        default:
            if let stopAfter = program.stopAfterText {
                if program.summary.isEmpty {
                    Text("\(Image(systemName: "moon.fill")) \(stopAfter)")
                } else {
                    Text("\(program.summary) · \(Image(systemName: "moon.fill")) \(stopAfter)")
                }
            } else {
                Text(verbatim: program.summary)
            }
        }
    }
}

/// No Program yet, or the one picked was deleted.
private struct EmptyPrograms: View {
    let hasPrograms: Bool
    let isSmall: Bool

    var body: some View {
        VStack(alignment: isSmall ? .leading : .center, spacing: 4) {
            if isSmall { Spacer(minLength: 0) }
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(.system(size: 22, weight: .semibold))
                .padding(.bottom, 4)
            Text(hasPrograms ? "Choose a Program" : "No Programs")
                .font(.headline)
            Text(hasPrograms ? "Touch and hold the widget to choose one." : "Tap to create one in VibePod.")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(isSmall ? .leading : .center)
        }
        .foregroundStyle(Color.primary)
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isSmall ? .bottomLeading : .center)
        .containerBackground(for: .widget) { WidgetPageBackground() }
        .widgetURL(hasPrograms ? nil : ProgramWidgetLink.new)
    }
}

/// Black, or white in light mode.
struct WidgetPageBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        colorScheme == .dark ? Color.black : Color.white
    }
}

private extension WidgetProgram {
    /// Something under its name: what it plays, or where it is.
    var hasSubtitle: Bool {
        switch state {
        case .idle: !summary.isEmpty || stopAfterText != nil
        case .playing: statusText != nil || !summary.isEmpty || stopAfterText != nil
        case .paused: true
        }
    }
}

private extension WidgetProgram.State {
    /// The app's tile edge: bright while it plays, faint set aside.
    var strokeOpacity: Double {
        switch self {
        case .idle: 0
        case .playing: 0.55
        case .paused: 0.3
        }
    }
}
