import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Configuration

/// What the widget offers: Home's suggestions, its Pinned, Recently Played
/// or Recently Added shelf, or playlists picked for it.
enum QuickPlaySource: String, AppEnum {
    case suggestions, pinned, recent, added, chosen

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Show")
    static let caseDisplayRepresentations: [QuickPlaySource: DisplayRepresentation] = [
        .suggestions: DisplayRepresentation(title: "Suggestions", image: .init(systemName: "sparkles")),
        .pinned: DisplayRepresentation(title: "Pinned", image: .init(systemName: "pin")),
        .recent: DisplayRepresentation(title: "Recently Played", image: .init(systemName: "clock")),
        .added: DisplayRepresentation(title: "Recently Added", image: .init(systemName: "square.stack")),
        .chosen: DisplayRepresentation(title: "Chosen Playlists", image: .init(systemName: "music.note.list")),
    ]

    /// Over its covers, on the large widget.
    var header: LocalizedStringKey {
        switch self {
        case .suggestions: "Suggestions"
        case .pinned: "Pinned"
        case .recent: "Recently Played"
        case .added: "Recently Added"
        case .chosen: "Playlists"
        }
    }

    /// What the large widget may show under it, in order.
    var below: [QuickPlaySource] {
        switch self {
        case .suggestions: [.recent, .added, .pinned]
        case .pinned: [.suggestions, .recent, .added]
        case .recent: [.suggestions, .added, .pinned]
        case .added: [.suggestions, .recent, .pinned]
        case .chosen: [.suggestions, .recent, .added, .pinned]
        }
    }
}

/// A playlist, as the app last wrote it, for picking the ones a widget offers.
struct QuickPlayPlaylistEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Playlist")
    static let defaultQuery = QuickPlayPlaylistQuery()

    let id: String
    let name: String
    let subtitle: String
    let artwork: String?

    var displayRepresentation: DisplayRepresentation {
        let cover = artwork.flatMap(QuickPlayStore.artworkURL).flatMap { try? Data(contentsOf: $0) }
        return DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(subtitle)",
            image: cover.map { DisplayRepresentation.Image(data: $0, isTemplate: false) } ?? .init(systemName: "music.note.list")
        )
    }
}

struct QuickPlayPlaylistQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [QuickPlayPlaylistEntity] {
        let playlists = Self.all()
        return identifiers.compactMap { id in playlists.first { $0.id == id } }
    }

    func entities(matching string: String) async throws -> [QuickPlayPlaylistEntity] {
        let key = string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return Self.all().filter {
            $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).contains(key)
        }
    }

    func suggestedEntities() async throws -> [QuickPlayPlaylistEntity] {
        Self.all()
    }

    private static func all() -> [QuickPlayPlaylistEntity] {
        QuickPlayStore.read().playlists.map {
            QuickPlayPlaylistEntity(id: $0.id, name: $0.title, subtitle: $0.subtitle, artwork: $0.artwork)
        }
    }
}

struct QuickPlayWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Quick Play"
    static let description = IntentDescription("Starts an album or a playlist with a tap: the widget then turns into the player.")

    @Parameter(title: "Show", default: .suggestions)
    var source: QuickPlaySource

    @Parameter(title: "Playlists", size: [.systemSmall: 10, .systemMedium: 10, .systemLarge: 10])
    var playlists: [QuickPlayPlaylistEntity]?

    static var parameterSummary: some ParameterSummary {
        When(\.$source, .equalTo, .chosen) {
            Summary {
                \.$source
                \.$playlists
            }
        } otherwise: {
            Summary {
                \.$source
            }
        }
    }
}

// MARK: - Timeline

/// A row of covers: what it shows, and the one in the middle.
struct QuickPlayShelf {
    let source: QuickPlaySource
    let items: [QuickPlayItem]
    let focus: Int
}

struct QuickPlayEntry: TimelineEntry {
    let date: Date
    let source: QuickPlaySource
    let items: [QuickPlayItem]
    let covers: [String: UIImage]
    let playingID: String?
    /// After a tap on one of its albums or playlists, until its back button.
    let showsPlayer: Bool
    let state: WidgetNowPlayingState
    var size = CGSize(width: 170, height: 170)
    /// The one in the middle of the covers.
    var focus = 0
    /// The large widget's second row.
    var below: QuickPlayShelf?

    var top: QuickPlayShelf { QuickPlayShelf(source: source, items: items, focus: focus) }

    func cover(of item: QuickPlayItem) -> UIImage? {
        item.artwork.flatMap { covers[$0] }
    }

    /// The large player's cards: the rest, without the one playing.
    var others: [QuickPlayItem] {
        Array(items.filter { $0.id != playingID }.prefix(6))
    }
}

struct QuickPlayProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> QuickPlayEntry {
        entry(source: .suggestions, chosen: [], snapshot: QuickPlayStore.read(), context: context)
    }

    func snapshot(for configuration: QuickPlayWidgetIntent, in context: Context) async -> QuickPlayEntry {
        entry(source: configuration.source, chosen: configuration.playlists ?? [], snapshot: QuickPlayStore.read(), context: context)
    }

    func timeline(for configuration: QuickPlayWidgetIntent, in context: Context) async -> Timeline<QuickPlayEntry> {
        let snapshot = QuickPlayStore.readIfAvailable()
        let entry = entry(source: configuration.source, chosen: configuration.playlists ?? [],
                          snapshot: snapshot ?? QuickPlaySnapshot(), context: context)
        // The app reloads it when what it offers or what plays changes;
        // unreadable, it tries again on its own.
        return Timeline(entries: [entry], policy: snapshot == nil ? .after(.now.addingTimeInterval(15 * 60)) : .never)
    }

    private func entry(source: QuickPlaySource, chosen: [QuickPlayPlaylistEntity], snapshot: QuickPlaySnapshot,
                       context: Context) -> QuickPlayEntry {
        let state = WidgetNowPlayingState.read()
        let items = Array(Self.offered(source, chosen: chosen, snapshot: snapshot).prefix(10))
        // Something else, without the ones above: the first with a few,
        // or else the one with the most.
        var below: QuickPlayShelf?
        if context.family == .systemLarge, !items.isEmpty {
            let shown = Set(items.map(\.id))
            let shelves = source.below.map { other in
                (other, Array(Self.offered(other, chosen: chosen, snapshot: snapshot).filter { !shown.contains($0.id) }.prefix(10)))
            }
            if let (other, rest) = shelves.first(where: { $0.1.count >= 3 }) ?? shelves.filter({ !$0.1.isEmpty }).max(by: { $0.1.count < $1.1.count }) {
                below = QuickPlayShelf(source: other, items: rest, focus: Self.focus(of: other, in: rest))
            }
        }
        var covers: [String: UIImage] = [:]
        for name in (items + (below?.items ?? [])).compactMap(\.artwork) where covers[name] == nil {
            covers[name] = QuickPlayStore.artwork(name)
        }
        return QuickPlayEntry(
            date: .now,
            source: source,
            items: items,
            covers: covers,
            playingID: snapshot.playingID,
            showsPlayer: QuickPlayMode.showsPlayer && state.hasTrack,
            state: state,
            size: context.displaySize,
            focus: Self.focus(of: source, in: items),
            below: below
        )
    }

    private static func offered(_ source: QuickPlaySource, chosen: [QuickPlayPlaylistEntity],
                                snapshot: QuickPlaySnapshot) -> [QuickPlayItem] {
        switch source {
        case .suggestions: snapshot.suggestions
        case .pinned: snapshot.pinned
        case .recent: snapshot.recent
        case .added: snapshot.added
        // As the app last wrote them: renamed, or with a new cover.
        case .chosen: chosen.compactMap { pick in snapshot.playlists.first { $0.id == pick.id } }
        }
    }

    /// Where its arrows left it, or the first.
    private static func focus(of source: QuickPlaySource, in items: [QuickPlayItem]) -> Int {
        QuickPlayFocus.itemID(for: source.rawValue).flatMap { id in items.firstIndex { $0.id == id } } ?? 0
    }
}

struct QuickPlayWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetKind.quickPlay, intent: QuickPlayWidgetIntent.self, provider: QuickPlayProvider()) { entry in
            QuickPlayWidgetView(entry: entry)
        }
        .configurationDisplayName("Quick Play")
        .description("Starts an album or a playlist with a tap: the widget then turns into the player.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

// MARK: - Views

struct QuickPlayWidgetView: View {
    let entry: QuickPlayEntry

    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .animation(.smooth(duration: 0.5), value: entry.showsPlayer)
            .animation(.spring(duration: 0.5, bounce: 0.18), value: entry.state.isPlaying)
            .animation(.smooth(duration: 0.55), value: entry.state.songID)
            .containerBackground(for: .widget) {
                ZStack {
                    if entry.showsPlayer {
                        PlayerGlow(colors: entry.state.palette, size: entry.size)
                            .id(entry.state.songID)
                            .transition(.opacity)
                    } else {
                        WidgetPageBackground()
                            .transition(.opacity)
                    }
                }
                .animation(.smooth(duration: 0.8), value: entry.state.songID)
                .animation(.smooth(duration: 0.5), value: entry.showsPlayer)
            }
            .widgetURL(entry.showsPlayer ? WidgetTapZone.background.url : nil)
    }

    @ViewBuilder
    private var content: some View {
        if entry.showsPlayer {
            QuickPlayPlayer(entry: entry, isLarge: family == .systemLarge, isSmall: family == .systemSmall)
                .transition(.blurReplace)
        } else if entry.items.isEmpty {
            QuickPlayEmpty(source: entry.source, isSmall: family == .systemSmall)
        } else if let below = entry.below {
            let layout = QuickPlayFlowLayout.stacked(in: entry.size)
            VStack(spacing: layout.rowGap) {
                QuickPlayCoverFlow(entry: entry, shelf: entry.top, layout: layout, header: entry.source.header)
                QuickPlayCoverFlow(entry: entry, shelf: below, layout: layout, header: below.source.header)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.blurReplace)
        } else {
            QuickPlayCoverFlow(entry: entry, shelf: entry.top, layout: QuickPlayFlowLayout(family: family, size: entry.size))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.blurReplace)
        }
    }
}

/// The Now Playing widget with a back button; on the large widget, four of
/// its albums and playlists under it, to switch at a tap.
private struct QuickPlayPlayer: View {
    let entry: QuickPlayEntry
    let isLarge: Bool
    let isSmall: Bool

    var body: some View {
        if isLarge {
            // Home's card size, three rows; the player gets the rest.
            let card: CGFloat = 56, rows = 3
            let cards = card * CGFloat(rows) + 8 * CGFloat(rows - 1)
            let top = max(entry.size.height - cards - 14, 0)
            VStack(spacing: 0) {
                NowPlayingLayout(state: entry.state, isWide: true, size: CGSize(width: entry.size.width, height: top), reservesCorner: true)
                    .frame(height: top)
                    .overlay(alignment: .topTrailing) { QuickPlayBackButton() }
                QuickPlayCards(entry: entry, items: entry.others, rows: rows, onGlow: true, height: card)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            }
        } else {
            NowPlayingLayout(state: entry.state, isWide: !isSmall, size: entry.size, reservesCorner: true)
                .overlay(alignment: .topTrailing) { QuickPlayBackButton() }
        }
    }
}

private struct QuickPlayBackButton: View {
    var body: some View {
        Button(intent: ShowQuickPlayChoicesIntent()) {
            Image(systemName: "chevron.backward")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 28, height: 28)
                .background(.white.opacity(0.16), in: .circle)
                .padding(8)
                .contentShape(.rect)
                .widgetAccentable()
        }
        .buttonStyle(.plain)
        .padding(2)
        .accessibilityLabel(Text("Back"))
    }
}

/// Home's suggestion cards, two by two: the cover, then the title.
private struct QuickPlayCards: View {
    let entry: QuickPlayEntry
    let items: [QuickPlayItem]
    let rows: Int
    /// On the player's glow rather than black or white.
    let onGlow: Bool
    let height: CGFloat

    var body: some View {
        VStack(spacing: 8) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 8) {
                    ForEach(0..<2, id: \.self) { column in
                        let index = row * 2 + column
                        if items.indices.contains(index) {
                            let item = items[index]
                            QuickPlayCard(item: item, cover: entry.cover(of: item), isPlaying: item.id == entry.playingID,
                                          source: entry.source, onGlow: onGlow, height: height)
                        } else {
                            QuickPlaySlot(onGlow: onGlow)
                                .frame(height: height)
                        }
                    }
                }
            }
        }
    }
}

private struct QuickPlayCard: View {
    let item: QuickPlayItem
    let cover: UIImage?
    let isPlaying: Bool
    let source: QuickPlaySource
    let onGlow: Bool
    let height: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 10) {
            QuickPlayCover(item: item, image: cover, isPlaying: isPlaying, side: height, onGlow: onGlow)
            Text(item.title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(onGlow ? Color.white : Color.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
        }
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .background(onGlow ? Color.white.opacity(0.12) : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
        .clipShape(ContainerRelativeShape())
        // On top, not around: around a tinted cover, a tap went astray.
        .overlay {
            QuickPlayTapArea(itemID: item.id, source: source)
        }
    }
}

/// The albums and playlists as the app's Cover Flow shows them: the one in
/// the middle faces you, the others turn toward it, stacked tight on both
/// sides, over the light their covers cast. The arrows, or a tap on a side
/// cover, bring the next one to the middle, round and round; a tap on the
/// middle one plays it.
private struct QuickPlayCoverFlow: View {
    let entry: QuickPlayEntry
    let shelf: QuickPlayShelf
    let layout: QuickPlayFlowLayout
    /// Over each of the large widget's two rows.
    var header: LocalizedStringKey?

    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        let items = shelf.items, focus = min(shelf.focus, items.count - 1)
        VStack(spacing: layout.gap) {
            if let header {
                Text(header)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, layout.margin + 2)
            }
            ZStack {
                // Tinted and clear Home Screens: no light.
                if renderingMode == .fullColor {
                    glow(items: items, focus: focus, layout: layout)
                        .id(focus)
                        .transition(.opacity)
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    cover(item, offset: Self.offset(of: index, focus: focus, count: items.count), layout: layout)
                }
            }
            .frame(width: entry.size.width, height: layout.side)
            bar(item: items[focus], previous: neighbor(-1), next: neighbor(1), layout: layout)
                .padding(.horizontal, layout.margin)
        }
        .animation(.smooth(duration: 0.45), value: focus)
    }

    /// Where it sits from the middle one: the next ones on the right, the
    /// last ones on the left.
    static func offset(of index: Int, focus: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        let ahead = ((index - focus) % count + count) % count
        return ahead > count / 2 ? ahead - count : ahead
    }

    private func neighbor(_ step: Int) -> QuickPlayItem? {
        let items = shelf.items
        guard items.count > 1 else { return nil }
        return items[((min(shelf.focus, items.count - 1) + step) % items.count + items.count) % items.count]
    }

    /// The app's: turned 38°, shrunk to three quarters, the closer ones on top.
    @ViewBuilder
    private func cover(_ item: QuickPlayItem, offset: Int, layout: QuickPlayFlowLayout) -> some View {
        let distance = abs(offset), turn = Double(offset.signum())
        let shown = distance <= layout.reach
        QuickPlayFlowCover(item: item, image: entry.cover(of: item), isPlaying: item.id == entry.playingID, side: layout.side)
            .overlay {
                if shown {
                    if distance == 0 {
                        QuickPlayTapArea(itemID: item.id, source: shelf.source)
                    } else {
                        Button(intent: FocusQuickPlayItemIntent(itemID: item.id, source: shelf.source.rawValue)) {
                            Rectangle().fill(.white.opacity(0.001))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(item.title))
                    }
                }
            }
            .rotation3DEffect(.degrees(turn * -38), axis: (x: 0, y: 1, z: 0), perspective: 0.25)
            .scaleEffect(distance == 0 ? 1 : 0.76)
            .offset(x: layout.x(of: offset))
            .opacity(shown ? 1 : 0)
            .zIndex(Double(100 - distance))
    }

    /// The app's light along the bottom of the covers: each tints the part
    /// under it, the middle one most, and it dies away past the outer ones.
    @ViewBuilder
    private func glow(items: [QuickPlayItem], focus: Int, layout: QuickPlayFlowLayout) -> some View {
        let width = entry.size.width
        let lit = items.enumerated().compactMap { index, item -> (x: CGFloat, width: CGFloat, color: UIColor, weight: CGFloat)? in
            let offset = Self.offset(of: index, focus: focus, count: items.count)
            guard abs(offset) <= layout.reach, let color = entry.cover(of: item).map(QuickPlayGlow.color) else { return nil }
            return (width / 2 + layout.x(of: offset), layout.side * (offset == 0 ? 1 : 0.62), color, max(1 - CGFloat(abs(offset)) * 0.3, 0.3))
        }
        .sorted { $0.x < $1.x }
        if let first = lit.first, let last = lit.last {
            let stops = [(x: first.x - first.width * 0.75, color: first.color, alpha: CGFloat(0))]
                + lit.map { (x: $0.x, color: $0.color, alpha: 0.58 * $0.weight) }
                + [(x: last.x + last.width * 0.75, color: last.color, alpha: CGFloat(0))]
            let height = layout.side * 0.85
            LinearGradient(stops: stops.map { stop in
                Gradient.Stop(color: Color(uiColor: stop.color.withAlphaComponent(stop.alpha * stop.color.cgColor.alpha)),
                              location: min(max(stop.x / width, 0), 1))
            }, startPoint: .leading, endPoint: .trailing)
            // Soft above and below, gone at the sides.
            .mask {
                EllipticalGradient(stops: [.init(color: .black, location: 0), .init(color: .black.opacity(0.68), location: 0.45),
                                           .init(color: .clear, location: 1)],
                                   center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
            }
            .frame(width: width, height: height)
            .offset(y: layout.side / 2 + height * 0.05)
            .allowsHitTesting(false)
        }
    }

    /// The middle one's title between the arrows.
    private func bar(item: QuickPlayItem, previous: QuickPlayItem?, next: QuickPlayItem?, layout: QuickPlayFlowLayout) -> some View {
        HStack(spacing: 6) {
            arrow("chevron.backward", to: previous, label: "Previous", layout: layout)
            VStack(spacing: 1) {
                Text(item.title)
                    .font(.system(size: layout.titleSize, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .minimumScaleFactor(0.85)
                if let subtitleSize = layout.subtitleSize {
                    Text(item.subtitle)
                        .font(.system(size: subtitleSize))
                        .foregroundStyle(Color.secondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .id(item.id)
            .transition(.opacity)
            arrow("chevron.forward", to: next, label: "Next", layout: layout)
        }
    }

    @ViewBuilder
    private func arrow(_ symbol: String, to target: QuickPlayItem?, label: LocalizedStringKey, layout: QuickPlayFlowLayout) -> some View {
        let glyph = Image(systemName: symbol)
            .font(.system(size: layout.arrow * 0.42, weight: .semibold))
            .foregroundStyle(Color.primary.opacity(0.8))
            .frame(width: layout.arrow, height: layout.arrow)
            .background(Color.primary.opacity(0.08), in: .circle)
            .widgetAccentable()
        if let target {
            Button(intent: FocusQuickPlayItemIntent(itemID: target.id, source: shelf.source.rawValue)) {
                glyph.contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(label))
        } else {
            // A single one: nowhere to go.
            glyph.hidden()
        }
    }
}

/// How big the covers are, and what's around them, for each size.
private struct QuickPlayFlowLayout {
    /// The middle cover's.
    let side: CGFloat
    /// How many covers each side: as many as show.
    let reach: Int
    let gap: CGFloat
    let margin: CGFloat
    let arrow: CGFloat
    let titleSize: CGFloat
    /// Nil on the small widget: the title alone.
    let subtitleSize: CGFloat?
    /// Between the large widget's two rows.
    var rowGap: CGFloat = 0

    init(family: WidgetFamily, size: CGSize) {
        switch family {
        case .systemSmall:
            self.init(side: min(size.height - 62, size.width * 0.62), width: size.width,
                      gap: 6, margin: 10, arrow: 24, titleSize: 13, subtitleSize: nil)
        case .systemLarge:
            self.init(side: min(size.width * 0.56, size.height * 0.55), width: size.width,
                      gap: 14, margin: 18, arrow: 32, titleSize: 17, subtitleSize: 14)
        default:
            self.init(side: size.height - 66, width: size.width,
                      gap: 6, margin: 14, arrow: 28, titleSize: 15, subtitleSize: 12)
        }
    }

    /// Each of the large widget's two rows: its header, the covers, then
    /// the title between the arrows.
    static func stacked(in size: CGSize) -> Self {
        let row = (size.height - 24 - 10) / 2
        var layout = Self(side: min(row - 58, size.width * 0.4), width: size.width,
                          gap: 4, margin: 14, arrow: 26, titleSize: 14, subtitleSize: 12)
        layout.rowGap = 10
        return layout
    }

    private init(side: CGFloat, width: CGFloat, gap: CGFloat, margin: CGFloat, arrow: CGFloat,
                 titleSize: CGFloat, subtitleSize: CGFloat?) {
        self.side = side.rounded()
        self.gap = gap
        self.margin = margin
        self.arrow = arrow
        self.titleSize = titleSize
        self.subtitleSize = subtitleSize
        // A turned cover is about 0.31 of a side wide each way.
        reach = max(1, Int(((width / 2 + side * 0.31 - side * 0.44) / (side * 0.34)).rounded(.up)))
    }

    /// The app's: a third of a cover between two, and the middle one
    /// pushing its neighbors aside.
    func x(of offset: Int) -> CGFloat {
        guard offset != 0 else { return 0 }
        let step = side * 0.34
        return CGFloat(offset) * step + CGFloat(offset.signum()) * (side * 0.78 - step)
    }
}

/// A cover in the flow, rounded as the app's are.
private struct QuickPlayFlowCover: View {
    let item: QuickPlayItem
    let image: UIImage?
    let isPlaying: Bool
    let side: CGFloat

    var body: some View {
        QuickPlayCover(item: item, image: image, isPlaying: isPlaying, side: side)
            // The placeholder's fill is see-through, and covers stack here.
            .background { WidgetPageBackground() }
            .clipShape(RoundedRectangle(cornerRadius: side * 0.093, style: .continuous))
    }
}

/// The light a cover casts, as the app works it out: the color covering
/// most of it, bright enough to read as light.
private enum QuickPlayGlow {
    static func color(for image: UIImage) -> UIColor {
        guard let cgImage = image.cgImage else { return UIColor(white: 1, alpha: 0.5) }
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return UIColor(white: 1, alpha: 0.5) }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        // Twelve hues, plus the grays; each keeps its pixels' sum.
        var buckets: [Int: (count: Int, r: CGFloat, g: CGFloat, b: CGFloat)] = [:]
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = CGFloat(pixels[index]) / 255, g = CGFloat(pixels[index + 1]) / 255, b = CGFloat(pixels[index + 2]) / 255
            var hue = CGFloat(0), saturation = CGFloat(0), brightness = CGFloat(0), alpha = CGFloat(0)
            UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            let key = saturation < 0.18 || brightness < 0.12 ? -1 : Int(hue * 12) % 12
            let sum = buckets[key] ?? (0, 0, 0, 0)
            buckets[key] = (sum.count + 1, sum.r + r, sum.g + g, sum.b + b)
        }
        let total = CGFloat(side * side)
        func average(_ key: Int) -> UIColor? {
            guard let sum = buckets[key], sum.count > 0 else { return nil }
            let count = CGFloat(sum.count)
            return UIColor(red: sum.r / count, green: sum.g / count, blue: sum.b / count, alpha: 1)
        }
        func light(_ color: UIColor, strength: CGFloat) -> UIColor {
            var hue = CGFloat(0), saturation = CGFloat(0), brightness = CGFloat(0), alpha = CGFloat(0)
            color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            return UIColor(hue: hue, saturation: min(saturation * 1.1, 1), brightness: max(brightness, 0.75), alpha: strength)
        }
        let colored = buckets.filter { $0.key != -1 }.max { $0.value.count < $1.value.count }
        let grays = CGFloat(buckets[-1]?.count ?? 0)
        if let colored, CGFloat(colored.value.count) >= grays, let color = average(colored.key) {
            return light(color, strength: 1)
        }
        // Mostly black, white or gray: its color, if it has one, glows
        // faintly; otherwise a neutral light as bright as the cover.
        if let colored, CGFloat(colored.value.count) / total > 0.08, let color = average(colored.key) {
            return light(color, strength: 0.55)
        }
        var white = CGFloat(0), alpha = CGFloat(0)
        (average(-1) ?? .black).getWhite(&white, alpha: &alpha)
        return UIColor(white: 1, alpha: 0.12 + 0.45 * white)
    }
}

private struct QuickPlayCover: View {
    let item: QuickPlayItem
    let image: UIImage?
    let isPlaying: Bool
    let side: CGFloat
    var onGlow = false

    var body: some View {
        ZStack {
            if let image {
                // Tinted and clear Home Screens: in shades of the tint.
                Image(uiImage: image)
                    .resizable()
                    .widgetAccentedRenderingMode(.accentedDesaturated)
                    .aspectRatio(contentMode: .fill)
            } else {
                // The app's placeholder.
                Rectangle()
                    .fill(onGlow ? AnyShapeStyle(Color.white.opacity(0.1)) : AnyShapeStyle(Color(uiColor: .tertiarySystemFill)))
                Image(systemName: item.placeholderSymbol)
                    .font(.system(size: max(12, side * 0.3), weight: .medium))
                    .foregroundStyle(onGlow ? AnyShapeStyle(Color.white.opacity(0.45)) : AnyShapeStyle(.tertiary))
            }
            if isPlaying {
                Color.black.opacity(0.38)
                Image(systemName: "waveform")
                    .font(.system(size: side * 0.3, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: side, height: side)
        .clipped()
    }
}

/// Plays the album or playlist under it.
private struct QuickPlayTapArea: View {
    let itemID: String
    let source: QuickPlaySource

    var body: some View {
        Button(intent: PlayQuickPlayItemIntent(itemID: itemID, source: source.rawValue)) {
            Rectangle()
                .fill(.white.opacity(0.001))
        }
        .buttonStyle(.plain)
    }
}

/// Where an album or a playlist would go: keeps the grid's shape.
private struct QuickPlaySlot: View {
    let onGlow: Bool

    var body: some View {
        ContainerRelativeShape()
            .fill(onGlow ? Color.white.opacity(0.06) : Color.primary.opacity(0.05))
    }
}

private struct QuickPlayEmpty: View {
    let source: QuickPlaySource
    let isSmall: Bool

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: isSmall ? 22 : 26, weight: .semibold))
            Text(message)
                .font(isSmall ? .caption : .footnote)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(Color.secondary)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var symbol: String {
        switch source {
        case .suggestions: "sparkles"
        case .pinned: "pin"
        case .recent: "clock"
        case .added: "square.stack"
        case .chosen: "music.note.list"
        }
    }

    private var message: LocalizedStringKey {
        switch source {
        case .suggestions: "Your albums and playlists appear here."
        case .pinned: "Pin albums and playlists in VibePod to find them here."
        case .recent: "Albums and playlists you play appear here."
        case .added: "Albums you add appear here."
        case .chosen: "Touch and hold the widget to choose playlists."
        }
    }
}
