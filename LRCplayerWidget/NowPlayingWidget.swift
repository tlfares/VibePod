import SwiftUI
import WidgetKit

struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let state: WidgetNowPlayingState
    /// The widget's size, so its views keep one fixed layout.
    var size = CGSize(width: 170, height: 170)
}

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: .now, state: .read(), size: context.displaySize)
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(NowPlayingEntry(date: .now, state: .read(), size: context.displaySize))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        // The app reloads it whenever the song or its playback changes.
        let entry = NowPlayingEntry(date: .now, state: .read(), size: context.displaySize)
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct NowPlayingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.nowPlaying, provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("Choose what the artwork, the song details and the rest of the widget open in VibePod's settings.")
        .supportedFamilies([.systemSmall, .systemMedium])
        // Its own 14-point margins, the same in both sizes.
        .contentMarginsDisabled()
    }
}

struct NowPlayingWidgetView: View {
    let entry: NowPlayingEntry

    @Environment(\.widgetFamily) private var family

    private var state: WidgetNowPlayingState { entry.state }

    var body: some View {
        NowPlayingLayout(state: state, isWide: family != .systemSmall, size: entry.size)
        // A pause eases the cover back like the player; a new song blurs in.
        .animation(.spring(duration: 0.5, bounce: 0.18), value: state.isPlaying)
        .animation(.smooth(duration: 0.55), value: state.songID)
        .containerBackground(for: .widget) {
            PlayerGlow(colors: state.palette, size: entry.size)
                .id(state.songID)
                .transition(.opacity)
                .animation(.smooth(duration: 0.8), value: state.songID)
        }
        .widgetURL(WidgetTapZone.background.url)
    }
}

/// One layout for both sizes, the cover at the top left in each: resizing
/// the widget carries the same pieces to their new places.
struct NowPlayingLayout: View {
    let state: WidgetNowPlayingState
    let isWide: Bool
    let size: CGSize
    /// Room at the top right for a button over it (Quick Play's back button).
    var reservesCorner = false

    /// Inside the 14-point margins.
    private var artworkSide: CGFloat {
        let height = size.height - 28
        return isWide ? height : min((size.width - 28) * 0.42, height - 80)
    }

    var body: some View {
        Group {
            if isWide {
                HStack(alignment: .top, spacing: 14) {
                    artwork
                    VStack(alignment: .leading, spacing: 0) {
                        details
                            .padding(.top, 2)
                            .padding(.trailing, reservesCorner ? 30 : 0)
                        Spacer(minLength: 6)
                        // The title gives up its second line before these shrink.
                        Group {
                            if state.showsProgress, state.hasTrack, state.duration > 0 {
                                WidgetProgress(state: state)
                                    .padding(.bottom, 2)
                            }
                            WidgetControls(isPlaying: state.isPlaying, isCompact: false)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    artwork
                    Spacer(minLength: 4)
                    details
                    Spacer().frame(height: 8)
                    WidgetControls(isPlaying: state.isPlaying, isCompact: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .padding(14)
    }

    /// The link sits on the cover, not around it: around the tinted
    /// cover, its tap went to the rest of the widget.
    private var artwork: some View {
        WidgetArtwork(state: state, side: artworkSide)
            .overlay {
                Link(destination: WidgetTapZone.artwork.url) {
                    Rectangle()
                        .fill(.white.opacity(0.001))
                }
            }
    }

    private var details: some View {
        Link(destination: WidgetTapZone.title.url) {
            titleAndArtist
        }
    }

    private var titleAndArtist: some View {
        VStack(alignment: .leading, spacing: isWide ? 2 : 1) {
            Text(state.title)
                .font(.system(size: isWide ? 16 : 14, weight: isWide ? .bold : .semibold))
                .foregroundStyle(.white)
                .lineLimit(isWide ? 2 : 1)
                .minimumScaleFactor(0.85)
            Text(state.artist)
                .font(.system(size: isWide ? 13.5 : 12))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(state.songID)
        .transition(.blurReplace(.upUp))
    }
}

/// The cover, a little smaller while paused, as in the player.
private struct WidgetArtwork: View {
    let state: WidgetNowPlayingState
    let side: CGFloat

    private var isLifted: Bool { state.isPlaying || !state.hasTrack }
    /// Paused, the cover eases back like the player's.
    private var shown: CGFloat { isLifted ? side : side * 0.9 }
    private var corner: CGFloat { max(7, shown * 0.1) }

    var body: some View {
        ZStack {
            if let artwork = state.artwork {
                // Tinted and clear Home Screens: the cover in shades of
                // the tint, not a flat silhouette.
                Image(uiImage: artwork)
                    .resizable()
                    .widgetAccentedRenderingMode(.accentedDesaturated)
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(.white.opacity(0.1))
                Image(systemName: "music.note")
                    .font(.system(size: shown * 0.32, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .frame(width: shown, height: shown)
        .id(state.songID)
        .transition(.blurReplace)
        .clipShape(.rect(cornerRadius: corner, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(isLifted ? 0.32 : 0.18), radius: shown * (isLifted ? 0.09 : 0.05), y: shown * (isLifted ? 0.045 : 0.02))
        .frame(width: side, height: side)
        .contentShape(.rect)
    }
}

/// The player's bar and times. Playing, the system runs it from the start
/// and end dates: no reload while the song plays.
private struct WidgetProgress: View {
    let state: WidgetNowPlayingState

    private var elapsed: Double { min(max(state.elapsed, 0), state.duration) }
    private var start: Date { state.anchor.addingTimeInterval(-elapsed) }
    private var end: Date { start.addingTimeInterval(state.duration) }

    var body: some View {
        VStack(spacing: 5) {
            bar
                .tint(.white)
            HStack(spacing: 8) {
                elapsedTime
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                remainingTime
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private var bar: some View {
        if state.isPlaying {
            ProgressView(timerInterval: start...end, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
        } else {
            ProgressView(value: elapsed, total: state.duration)
        }
    }

    @ViewBuilder
    private var elapsedTime: some View {
        if state.isPlaying {
            Text(timerInterval: start...end, countsDown: false)
        } else {
            Text(verbatim: Self.format(elapsed, rounding: .down))
        }
    }

    @ViewBuilder
    private var remainingTime: some View {
        if state.isPlaying {
            Text(verbatim: "-") + Text(timerInterval: start...end, countsDown: true)
        } else {
            Text(verbatim: "-" + Self.format(state.duration - elapsed, rounding: .up))
        }
    }

    /// Elapsed rounds down and remaining up, like the running timers.
    private static func format(_ seconds: Double, rounding: FloatingPointRoundingRule) -> String {
        let total = Int(max(seconds, 0).rounded(rounding))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct WidgetControls: View {
    let isPlaying: Bool
    let isCompact: Bool

    private var target: CGFloat { isCompact ? 34 : 44 }

    var body: some View {
        HStack(spacing: 0) {
            Button(intent: PreviousTrackIntent()) {
                skipGlyph("backward.fill")
            }
            Spacer(minLength: 0)
            Button(intent: TogglePlaybackIntent()) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: isCompact ? 22 : 27, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(.white)
                    .frame(width: target, height: target)
                    .contentShape(.rect)
                    .widgetAccentable()
            }
            Spacer(minLength: 0)
            Button(intent: NextTrackIntent()) {
                skipGlyph("forward.fill")
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, isCompact ? 0 : 8)
    }

    private func skipGlyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: isCompact ? 16 : 20, weight: .semibold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: target, height: target)
            .contentShape(.rect)
    }
}

/// The player's background: four soft blooms of the cover's colors over a
/// deep dark, then the same veil and bottom shade.
struct PlayerGlow: View {
    let colors: [Color]
    let size: CGSize

    private static let centers: [UnitPoint] = [
        UnitPoint(x: 0.12, y: 0.14), UnitPoint(x: 0.88, y: 0.14),
        UnitPoint(x: 0.12, y: 0.82), UnitPoint(x: 0.88, y: 0.82)
    ]

    var body: some View {
        let radius = max(size.width, size.height) * 0.55
        ZStack {
            Color(red: 0.05, green: 0.05, blue: 0.07)
            ForEach(0..<4, id: \.self) { index in
                RadialGradient(
                    stops: Self.stops(for: color(at: index)),
                    center: Self.centers[index],
                    startRadius: 0,
                    endRadius: radius
                )
            }
            Color.black.opacity(0.2)
            LinearGradient(
                colors: [.clear, .black.opacity(0.12), .black.opacity(0.38)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private func color(at index: Int) -> Color {
        let palette = colors.isEmpty ? WidgetPalette.fallback : colors
        return palette[index % palette.count]
    }

    private static func stops(for color: Color) -> [Gradient.Stop] {
        [
            .init(color: color.opacity(0.92), location: 0),
            .init(color: color.opacity(0.68), location: 0.25),
            .init(color: color.opacity(0.35), location: 0.55),
            .init(color: color.opacity(0.12), location: 0.8),
            .init(color: color.opacity(0), location: 1)
        ]
    }
}
