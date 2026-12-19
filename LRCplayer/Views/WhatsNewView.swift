import SwiftUI

/// What's new in this version, shown once after an update; on a first
/// launch, a welcome instead. Each release with something to tell adds its
/// entries to `features` and changes `currentID`.
enum WhatsNew {
    /// Shown once per value: change it with every release worth telling.
    static let currentID = "2026-12-19"

    struct Feature: Identifiable {
        let symbol: String
        let title: LocalizedStringResource
        let detail: LocalizedStringResource
        var id: String { symbol }
    }

    enum Content: String, Identifiable {
        case welcome, update
        var id: String { rawValue }
    }

    /// This release's.
    static var features: [Feature] {
        // Most important first.
        var features = [
            Feature(symbol: "waveform.and.mic",
                    title: LocalizedStringResource("Mashup, Reworked", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Arrange the music, pick a cover style, and come back to a mashup without waiting: its separated tracks are kept.", comment: "What's New: the reworked Mashup")),
            Feature(symbol: "film.stack",
                    title: LocalizedStringResource("Import Your Videos", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Add a video from Photos or Files as a song, with a cover cropped from any moment.", comment: "What's New: importing videos")),
            Feature(symbol: "play.rectangle",
                    title: LocalizedStringResource("Much Faster Video Loading", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Music videos start sooner, are found more often, and full screen carries on into the next song.", comment: "What's New: faster music videos")),
            Feature(symbol: "person.crop.rectangle.stack",
                    title: LocalizedStringResource("Artist Channels", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("An artist posts on a channel with another name? Add it from Wrong Video/Timing? to find their videos.", comment: "What's New: artist channel names")),
            Feature(symbol: "sparkles",
                    title: LocalizedStringResource("A Smarter On-Device Assistant", comment: "What's New: a feature title"),
                    detail: LocalizedStringResource("Without a key, the Assistant runs on Apple Intelligence: ask anything about your library, follow up, or make a playlist on a subject.", comment: "What's New: the on-device Assistant")),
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
                    detail: LocalizedStringResource("Rearrange them from a program’s menu, and see when each step starts in the editor.", comment: "What's New: rearranging programs and the time scale")),
        ]
        if SongDragPayload.isEnabled {
            features.insert(Feature(symbol: "hand.draw",
                                    title: LocalizedStringResource("Drag and Drop", comment: "What's New: a feature title"),
                                    detail: LocalizedStringResource("Drag songs and albums onto a playlist, or onto the player to play them last.", comment: "What's New: drag and drop, iPad and Mac")),
                            at: 7)
        }
        return features
    }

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

/// Apple's own What's New: a large title, a few rows, Continue.
struct WhatsNewView: View {
    let content: WhatsNew.Content
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false

    private var features: [WhatsNew.Feature] {
        content == .welcome ? WhatsNew.welcome : WhatsNew.features
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 40) {
                Text(content == .welcome ? "Welcome to VibePod" : "What’s New in VibePod")
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.primary)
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
            }
            .padding(.horizontal, 32)
            .padding(.top, 56)
            .padding(.bottom, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) {
            Button {
                dismiss()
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

    private func row(_ feature: WhatsNew.Feature) -> some View {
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
