import SwiftUI

/// What's new in this version, shown once after an update; on a first
/// launch, a welcome instead. Each release with something to tell adds its
/// entries to `features` and changes `currentID`.
enum WhatsNew {
    /// Shown once per value: change it with every release worth telling.
    static let currentID = "2026-12-24"

    struct Feature: Identifiable {
        let symbol: String
        let title: LocalizedStringResource
        let detail: LocalizedStringResource
        /// Where touching it goes, to try it at once.
        var action: Action? = nil
        var id: String { symbol }
    }

    enum Action {
        case games, importVideo, assistant, programs
    }

    enum Content: String, Identifiable {
        case welcome, update
        var id: String { rawValue }
    }

    /// This release's, most important first.
    static let features: [Feature] = [
        Feature(symbol: "slider.vertical.3",
                title: LocalizedStringResource("Remix", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Any song remade in one of 12 styles, from house to slowed + reverb, with its own cover and a video clip to share. In the Lab.", comment: "What's New: the Remix tool"),
                action: .games),
        Feature(symbol: "text.bubble",
                title: LocalizedStringResource("Ask About This Song", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("In the player’s ··· menu: the Assistant knows the song and its lyrics, and answers without leaving the player.", comment: "What's New: asking the Assistant in the player")),
        Feature(symbol: "sparkles",
                title: LocalizedStringResource("The Assistant Keeps Up", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("On device, it follows the conversation, corrects the playlist it just made, and shows the lines that put each song there.", comment: "What's New: the on-device Assistant's follow-ups"),
                action: .assistant),
        Feature(symbol: "play.rectangle.on.rectangle",
                title: LocalizedStringResource("Videos That Carry On", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("The next song’s video loads right in the same frame, and videos pick up again when you come back to the app.", comment: "What's New: videos going from song to song")),
        Feature(symbol: "list.bullet.rectangle",
                title: LocalizedStringResource("Queue in Full Screen", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("With a video in landscape and its lyrics open, swipe once more the same way to see what’s next.", comment: "What's New: the queue over a full-screen video")),
        Feature(symbol: "wand.and.stars",
                title: LocalizedStringResource("Smoother Animations", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Closing the player, turning the screen, and going between lyrics and queue.", comment: "What's New: smoother player animations")),
        Feature(symbol: "arrow.turn.down.left",
                title: LocalizedStringResource("Fix Line Breaks", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Pause and hold a line of lyrics to split it, or to move words to the line before or after.", comment: "What's New: the line breaks tool")),
        Feature(symbol: "text.magnifyingglass",
                title: LocalizedStringResource("Play from a Line", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Found a song by its lyrics? Hold it in Search to start right there.", comment: "What's New: playing from the line found in Search")),
        Feature(symbol: "clock.arrow.circlepath",
                title: LocalizedStringResource("Throwback Autolists", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("What you played most one, two or more years ago, from your listening history.", comment: "What's New: autolists of a past period")),
        Feature(symbol: "metronome",
                title: LocalizedStringResource("Mashups That Fit", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Pairs that go well together, and songs at the same tempo as the one you picked.", comment: "What's New: Mashup suggestions"),
                action: .games),
        Feature(symbol: "square.and.arrow.up",
                title: LocalizedStringResource("Better Shared Playlists", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Add a description, choose each song’s cover, and Bandcamp joins the links.", comment: "What's New: shared playlists")),
        Feature(symbol: "character.bubble",
                title: LocalizedStringResource("Translate Into Another Language", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Lyrics already in your language can now be translated too.", comment: "What's New: translating lyrics already in one's language")),
        Feature(symbol: "bubble.left.and.bubble.right",
                title: LocalizedStringResource("Send Your Feedback", comment: "What's New: a feature title"),
                detail: LocalizedStringResource("Ideas and bugs go straight to the developer, from About in Settings. Earlier updates are at the bottom of this page.", comment: "What's New: About, feedback and earlier updates")),
    ]

    /// One release's panel.
    struct Release: Identifiable {
        let id: String
        let features: [Feature]
        /// The day it came out (its id).
        var date: Date? {
            try? Date(id + "T12:00:00Z", strategy: .iso8601)
        }
    }

    /// Newest first: this one, then the ones before, for anyone who missed some.
    static var releases: [Release] {
        [Release(id: currentID, features: features)] + earlier
    }

    private static var december19: [Feature] {
        // Most important first.
        var features = [
            Feature(symbol: "waveform.and.mic",
                    title: LocalizedStringResource("Mashup, Reworked", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Arrange the music, pick a cover style, and come back to a mashup without waiting: its separated tracks are kept.", comment: "What's New: the reworked Mashup"),
                    action: .games),
            Feature(symbol: "film.stack",
                    title: LocalizedStringResource("Import Your Videos", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Add a video from Photos or Files as a song, with a cover cropped from any moment.", comment: "What's New: importing videos"),
                    action: .importVideo),
            Feature(symbol: "play.rectangle",
                    title: LocalizedStringResource("Much Faster Video Loading", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Music videos start sooner, are found more often, and full screen carries on into the next song.", comment: "What's New: faster music videos")),
            Feature(symbol: "person.crop.rectangle.stack",
                    title: LocalizedStringResource("Artist Channels", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("An artist posts on a channel with another name? Add it from Wrong Video/Timing? to find their videos.", comment: "What's New: artist channel names")),
            Feature(symbol: "sparkles",
                    title: LocalizedStringResource("A Smarter On-Device Assistant", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Without a key, the Assistant runs on Apple Intelligence: ask anything about your library, follow up, or make a playlist on a subject.", comment: "What's New: the on-device Assistant"),
                    action: .assistant),
            Feature(symbol: "rectangle.3.group",
                    title: LocalizedStringResource("New Widgets", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Quick Play and Programs, right on your Home Screen.", comment: "What's New: the new widgets")),
            Feature(symbol: "arrow.uturn.backward.circle",
                    title: LocalizedStringResource("Undo", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Deleted a playlist or a program by mistake? Undo it from the banner at the top.", comment: "What's New: the undo banner")),
            Feature(symbol: "square.stack",
                    title: LocalizedStringResource("More by the Artist", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("The artist’s other albums in Cover Flow, right under an album’s songs.", comment: "What's New: the More by section on album pages")),
            Feature(symbol: "eye.slash",
                    title: LocalizedStringResource("Keep a Song Out of Your Stats", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Turn on Never Include in Stats in a song’s Info: its time still counts, nothing else does.", comment: "What's New: excluding a song from the stats")),
            Feature(symbol: "line.3.horizontal.decrease.circle",
                    title: LocalizedStringResource("Finer Autolists", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Pick several decades, or every artist or genre but a few.", comment: "What's New: autolist rules")),
            Feature(symbol: "square.grid.2x2",
                    title: LocalizedStringResource("Better Programs", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Rearrange them from a program’s menu, and see when each step starts in the editor.", comment: "What's New: rearranging programs and the time scale"),
                    action: .programs),
        ]
        if SongDragPayload.isEnabled {
            features.insert(Feature(symbol: "hand.draw",
                                    title: LocalizedStringResource("Drag and Drop", comment: "What's New: a feature title"),
                                    detail: LocalizedStringResource("Drag songs and albums onto a playlist, or onto the player to play them last.", comment: "What's New: drag and drop, iPad and Mac")),
                            at: 7)
        }
        return features
    }

    private static let earlier: [Release] = [
        Release(id: "2026-12-19", features: december19),
        Release(id: "2026-12-14", features: [
            Feature(symbol: "waveform.and.mic",
                    title: LocalizedStringResource("Mashup", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Put the vocals of one song over another’s music, in Games.", comment: "What's New, an earlier release: Mashup")),
            Feature(symbol: "list.bullet",
                    title: LocalizedStringResource("Queue in the Player", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Show the queue like the lyrics, and pull down for what played before.", comment: "What's New, an earlier release: the queue in the player")),
            Feature(symbol: "magnifyingglass",
                    title: LocalizedStringResource("Smarter Search", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("A top result, your recent searches, and typos forgiven.", comment: "What's New, an earlier release: search")),
            Feature(symbol: "rectangle.3.group",
                    title: LocalizedStringResource("Reworked Widget", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("The player’s colors, animations, and an optional progress bar.", comment: "What's New, an earlier release: the widget")),
        ]),
        Release(id: "2026-12-10", features: [
            Feature(symbol: "chart.bar.xaxis",
                    title: LocalizedStringResource("ListenBrainz", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Connect your account in Settings › Extras, then open any artist, album or song from Stats.", comment: "What's New, an earlier release: ListenBrainz")),
            Feature(symbol: "point.3.filled.connected.trianglepath.dotted",
                    title: LocalizedStringResource("Echoes", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("A new game in Games: the lines your songs have in common.", comment: "What's New, an earlier release: Echoes")),
            Feature(symbol: "wand.and.stars",
                    title: LocalizedStringResource("A Smoother Player", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Softer transitions in Now Playing and Cover Flow, and wider lyrics in landscape.", comment: "What's New, an earlier release: a smoother player")),
            Feature(symbol: "internaldrive",
                    title: LocalizedStringResource("Lighter Storage", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Identical covers now take up space only once.", comment: "What's New, an earlier release: storage")),
        ]),
        Release(id: "2026-11-30", features: [
            Feature(symbol: "square.and.arrow.up",
                    title: LocalizedStringResource("Share a Playlist", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("As a web page, with links to Spotify, Apple Music, Deezer and YouTube Music.", comment: "What's New, an earlier release: sharing playlists")),
            Feature(symbol: "house",
                    title: LocalizedStringResource("New on Home", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Favorites of the Moment, To Rediscover, and your recent playlists in their own carousel.", comment: "What's New, an earlier release: Home shelves")),
            Feature(symbol: "bolt",
                    title: LocalizedStringResource("Faster Launch", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("The first seconds after opening VibePod are smoother.", comment: "What's New, an earlier release: a faster launch")),
        ]),
    ]

    /// The first launch's.
    static let welcome = [
        Feature(symbol: "quote.bubble",
                title: LocalizedStringResource("Synced Lyrics", comment: "Welcome: a feature title"),
                detail: LocalizedStringResource("Lyrics that follow the music, line by line or word by word.", comment: "Welcome: synced lyrics")),
        Feature(symbol: "sparkles.rectangle.stack",
                title: LocalizedStringResource("Programs and Autolists", comment: "Welcome: a feature title"),
                detail: LocalizedStringResource("Playlists that build themselves, and listening sessions made to measure.", comment: "Welcome: programs and autolists")),
        Feature(symbol: "gamecontroller",
                title: LocalizedStringResource("Games", comment: "Welcome: a feature title"),
                detail: LocalizedStringResource("Play with your own music: guess the next lyrics, the song, and more.", comment: "Welcome: games")),
        Feature(symbol: "icloud",
                title: LocalizedStringResource("On All Your Devices", comment: "Welcome: a feature title"),
                detail: LocalizedStringResource("Turn on Device Sync in Settings to find your library on iPhone, iPad and Mac.", comment: "Welcome: device sync")),
    ]

    private static let seenKey = "whatsNewSeen"

    /// What this launch shows, if anything; then it's seen.
    @MainActor
    static func pending(libraryIsEmpty: Bool) -> Content? {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: seenKey) != currentID else { return nil }
        defaults.set(currentID, forKey: seenKey)
        return libraryIsEmpty ? .welcome : .update
    }
}

/// Apple's own What's New: a large title, a few rows, Continue; at the
/// bottom, the release before.
struct WhatsNewView: View {
    let content: WhatsNew.Content
    /// A row touched: the sheet goes, then this.
    var onAction: (WhatsNew.Action) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WhatsNewPage(content: content, index: 0, close: { dismiss() }, onAction: onAction)
                .navigationDestination(for: Int.self) { index in
                    WhatsNewPage(content: content, index: index, close: { dismiss() }, onAction: onAction)
                }
        }
    }
}

private struct WhatsNewPage: View {
    let content: WhatsNew.Content
    /// In `WhatsNew.releases`.
    let index: Int
    let close: () -> Void
    let onAction: (WhatsNew.Action) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private var features: [WhatsNew.Feature] {
        content == .welcome ? WhatsNew.welcome : WhatsNew.releases[index].features
    }

    private var hasPrevious: Bool {
        content == .update && index + 1 < WhatsNew.releases.count
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 40) {
                VStack(spacing: 6) {
                    Text(content == .welcome ? "Welcome to VibePod" : "What’s New in VibePod")
                        .font(.largeTitle.bold())
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.primary)
                    // An earlier release: when it came out.
                    if index > 0, let date = WhatsNew.releases[index].date {
                        Text(date, format: .dateTime.day().month(.wide).year())
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .opacity(appeared ? 1 : 0)
                .animation(.smooth(duration: 0.5), value: appeared)

                VStack(alignment: .leading, spacing: 28) {
                    ForEach(Array(features.enumerated()), id: \.element.id) { index, feature in
                        row(feature)
                            .opacity(appeared ? 1 : 0)
                            .offset(y: appeared || reduceMotion ? 0 : 14)
                            .animation(.smooth(duration: 0.55).delay(0.12 + Double(index) * 0.07), value: appeared)
                    }
                }

                if hasPrevious {
                    NavigationLink(value: index + 1) {
                        Text("Previous Update")
                            .font(.subheadline.weight(.semibold))
                    }
                    .opacity(appeared ? 1 : 0)
                    .animation(.smooth(duration: 0.5).delay(0.3), value: appeared)
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, index == 0 ? 56 : 8)
            .padding(.bottom, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .toolbar(index == 0 ? .hidden : .visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button {
                close()
            } label: {
                Text("Continue")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .padding(.horizontal, 32)
            .padding(.bottom, 16)
            .frame(maxWidth: 520)
        }
        .onAppear { appeared = true }
    }

    @ViewBuilder
    private func row(_ feature: WhatsNew.Feature) -> some View {
        if let action = feature.action {
            Button {
                close()
                onAction(action)
            } label: {
                HStack(alignment: .center, spacing: 8) {
                    rowContent(feature)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        } else {
            rowContent(feature)
        }
    }

    private func rowContent(_ feature: WhatsNew.Feature) -> some View {
        HStack(alignment: .top, spacing: 18) {
            Image(systemName: feature.symbol)
                .font(.title.weight(.regular))
                .foregroundStyle(.tint)
                .frame(width: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(feature.title)
                    .font(.headline)
                    .foregroundStyle(Color.primary)
                Text(feature.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
