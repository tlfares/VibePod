import SwiftUI
import TipKit

// MARK: - Tips

/// What the Mashup screen's tips depend on.
enum MashupTips {
    /// Both songs are ready: the controls do something.
    @Parameter static var isReady: Bool = false
    /// The music can follow the vocals' song.
    @Parameter static var canArrange: Bool = false

    /// One at a time, in this order; each one gone once its control is used.
    @MainActor static func group() -> TipGroup {
        TipGroup(.firstAvailable) {
            LineUp()
            Nudge()
            TempoAndKey()
            Arrange()
            Drafts()
        }
    }

    /// The first one says it for all the others: touch and hold to know.
    struct LineUp: Tip {
        var title: Text { Text("Line Up") }
        var message: Text? {
            Text("Puts the vocals on the music’s beat, where they fit best. Touch and hold any button to see what it does.")
        }
        var image: Image? { Image(systemName: "wand.and.stars") }
        var rules: [Rule] { #Rule(MashupTips.$isReady) { $0 } }
    }

    struct Nudge: Tip {
        var title: Text { Text("Beat by Beat") }
        var message: Text? {
            Text("Moves the vocals one beat earlier or later. You can also drag them along the music.")
        }
        var image: Image? { Image(systemName: "arrow.left.and.right") }
        var rules: [Rule] { #Rule(MashupTips.$isReady) { $0 } }
    }

    struct TempoAndKey: Tip {
        var title: Text { Text("Tempo and Key") }
        var message: Text? {
            Text("Plays the vocals at the music’s tempo, and raises or lowers them to fit it.")
        }
        var image: Image? { Image(systemName: "metronome.fill") }
        var rules: [Rule] { #Rule(MashupTips.$isReady) { $0 } }
    }

    struct Arrange: Tip {
        var title: Text { Text("Arrange the Music") }
        var message: Text? {
            Text("Repeats or skips parts of the music so its verses and choruses fall under the vocals’.")
        }
        var image: Image? { Image(systemName: "rectangle.split.3x1") }
        var rules: [Rule] { #Rule(MashupTips.$canArrange) { $0 } }
    }

    struct Drafts: Tip {
        var title: Text { Text("Keep It for Later") }
        var message: Text? {
            Text("Keeps these songs and their settings. Find them again in Drafts.")
        }
        var image: Image? { Image(systemName: "bookmark") }
        var rules: [Rule] { #Rule(MashupTips.$isReady) { $0 } }
    }
}

// MARK: - Touch and hold

extension View {
    /// Touch and hold: a word on what the control does, above its actions,
    /// in a menu coming out of it.
    func explained<S: Shape, Items: View>(_ text: LocalizedStringKey, in shape: S, @ViewBuilder items: () -> Items) -> some View {
        contentShape(.contextMenuPreview, shape)
            .contextMenu {
                Section {
                    items()
                } header: {
                    Text(text)
                }
            }
            // White icons, like the screen's.
            .tint(.white)
    }
}
