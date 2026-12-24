import PhotosUI
import SwiftUI
import TipKit
import UIKit

// MARK: - Names

extension RemixStyle {
    /// The same in every language.
    var name: String {
        switch self {
        case .house: "House"
        case .frenchTouch: "French Touch"
        case .festival: "Festival"
        case .drumAndBass: "Drum & Bass"
        case .futureBass: "Future Bass"
        case .phonk: "Phonk"
        case .hardstyle: "Hardstyle"
        case .reggaeton: "Reggaeton"
        case .synthwave: "Synthwave"
        case .lofi: "Lo-Fi"
        case .slowed: "Slowed + Reverb"
        case .spedUp: "Sped Up"
        }
    }

    /// "House Remix"; the ones that keep the song whole aren't quite one.
    var title: String { keepsSong ? name : "\(name) Remix" }

    var detail: LocalizedStringKey {
        switch self {
        case .house: "A steady kick, a bouncing bass and piano chords."
        case .frenchTouch: "The song’s own music looped and filtered over a disco beat."
        case .festival: "Big chords and a huge drop."
        case .drumAndBass: "Fast broken drums over a deep bass."
        case .futureBass: "Wide, wobbling chords and chopped vocals."
        case .phonk: "Cowbells and a saturated bass."
        case .hardstyle: "The hardest kick, very fast."
        case .reggaeton: "The dembow rhythm, made for dancing."
        case .synthwave: "Eighties synths, driving by night."
        case .lofi: "Slow, soft and dusty, to unwind."
        case .slowed: "The whole song slower and deeper, in a huge room."
        case .spedUp: "The whole song faster and higher."
        }
    }

    /// Its colours, dark then light: the cover's.
    var tones: (dark: UIColor, light: UIColor) {
        func color(_ hue: CGFloat, _ saturation: CGFloat, _ brightness: CGFloat) -> UIColor { UIColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1) }
        return switch self {
        case .house: (color(0.97, 0.85, 0.30), color(0.11, 0.55, 1))
        case .frenchTouch: (color(0.62, 0.90, 0.26), color(0.13, 0.62, 1))
        case .festival: (color(0.66, 0.85, 0.34), color(0.50, 0.45, 1))
        case .drumAndBass: (color(0.42, 0.90, 0.16), color(0.27, 0.60, 0.98))
        case .futureBass: (color(0.75, 0.75, 0.38), color(0.93, 0.35, 1))
        case .phonk: (color(0.99, 0.95, 0.14), color(0.99, 0.72, 1))
        case .hardstyle: (color(0.03, 0.95, 0.22), color(0.14, 0.75, 1))
        case .reggaeton: (color(0.52, 0.90, 0.24), color(0.09, 0.50, 1))
        case .synthwave: (color(0.71, 0.90, 0.28), color(0.90, 0.55, 1))
        case .lofi: (color(0.06, 0.45, 0.24), color(0.10, 0.28, 0.96))
        case .slowed: (color(0.67, 0.55, 0.20), color(0.72, 0.24, 0.94))
        case .spedUp: (color(0.88, 0.85, 0.38), color(0.46, 0.42, 1))
        }
    }
}

extension RemixBlock.Role {
    /// The ones to choose from: a drop without its voice is a hook.
    static let choices: [RemixBlock.Role] = [.intro, .verse, .build, .drop, .breakdown, .outro]

    var name: String {
        switch self {
        case .intro: String(localized: "Intro", comment: "A section of a remix")
        case .verse: String(localized: "Groove", comment: "A section of a remix: the voice over a light rhythm")
        case .build: String(localized: "Build-Up", comment: "A section of a remix: it rises to the drop")
        case .drop, .hook: String(localized: "Drop", comment: "A section of a remix: its loudest moment")
        case .breakdown: String(localized: "Break", comment: "A section of a remix: the drums stop")
        case .outro: String(localized: "Outro", comment: "A section of a remix")
        }
    }

    var symbol: String {
        switch self {
        case .intro: "arrow.right.to.line"
        case .verse: "waveform.path"
        case .build: "chart.line.uptrend.xyaxis"
        case .drop, .hook: "flame"
        case .breakdown: "leaf"
        case .outro: "arrow.right"
        }
    }

    /// How full it is, 0 to 1.
    var intensity: Double {
        switch self {
        case .intro, .outro: 0.35
        case .verse: 0.5
        case .build: 0.7
        case .drop, .hook: 1
        case .breakdown: 0.2
        }
    }
}

extension RemixBlock {
    /// A song kept whole has its own parts, not a remix's.
    func name(in style: RemixStyle) -> String {
        guard style.keepsSong else { return role.name }
        return switch role {
        case .intro, .build, .outro: role.name
        case .verse: String(localized: "Verse", comment: "A part of a song")
        case .drop: String(localized: "Chorus", comment: "A part of a song")
        case .hook: String(localized: "Instrumental", comment: "A part of a song without singing")
        case .breakdown: String(localized: "Bridge", comment: "A part of a song, usually once near its end")
        }
    }

    func symbol(in style: RemixStyle) -> String {
        guard style.keepsSong else { return role.symbol }
        return switch role {
        case .verse: "music.mic"
        case .drop: "star"
        case .hook: "guitars"
        default: role.symbol
        }
    }
}

extension RemixLayer {
    var name: LocalizedStringKey {
        switch self {
        case .drums: "Drums"
        case .bass: "Bass"
        case .synths: "Synths"
        case .chops: "Chopped Vocals"
        case .original: "Original Music"
        }
    }

    var symbol: String {
        switch self {
        case .drums: "circle.grid.2x2"
        case .bass: "speaker.wave.3"
        case .synths: "pianokeys"
        case .chops: "scissors"
        case .original: "music.note"
        }
    }
}

// MARK: - In the library

/// Where remixes go once added to the library: their playlist, their lyrics.
@MainActor
enum RemixLibrary {
    /// A library remix whose song is still there, with the model to split it.
    static func canEdit(_ song: Song) -> Bool {
        guard let origin = song.remix, SingAlongModel.shared.isInstalled else { return false }
        return AppModel.shared.libraryService.song(withID: origin.song) != nil
    }

    /// Back on the stage, as it was added.
    static func edit(_ song: Song) {
        guard canEdit(song) else { return }
        MashupLibrary.present { songs, close in RemixView(songs: songs, editing: song, onClose: close) }
    }

    /// Where a library remix's song is as it plays. Those made before it was
    /// kept with them: from what was heard in the song, if it's still there.
    static func cues(of remix: Song) -> [RemixCue] {
        guard let origin = remix.remix else { return [] }
        if let cues = origin.cues { return cues }
        if let known = knownCues[remix.id], known.recipe == origin.recipe { return known.cues }
        let cues = RemixAnalysisStore.load(origin.song).map { origin.recipe.cues($0) } ?? []
        knownCues[remix.id] = (origin.recipe, cues)
        return cues
    }

    private static var knownCues: [UUID: (recipe: RemixRecipe, cues: [RemixCue])] = [:]

    /// The song's lyrics where the remix sings them, their word timings too.
    static func writeLyrics(for remix: Song, from song: Song, recipe: RemixRecipe, analysis: RemixSong, library: LibraryService) -> String? {
        guard let source = library.resolvedLyricsURL(for: song),
              let lyrics = LRCParser.parse(url: source), lyrics.hasTimedLyrics else { return nil }
        let lines = lines(lyrics, timings: WordSyncStore.load(for: song.id, lyrics: lyrics), recipe: recipe, analysis: analysis)
        return MashupLibrary.store(lines, for: remix, folder: "Remixes", library: library)
    }

    /// The song's lines where the remix sings them.
    static func lines(_ lyrics: LRCLyrics, timings: [LyricsLine.ID: [WordTiming]], recipe: RemixRecipe, analysis: RemixSong) -> [MashupLibrary.LyricLine] {
        // Where each line is on the song's own beats.
        let beats = lyrics.lines.map { analysis.beat(at: $0.time - lyrics.offset) }
        var lines: [MashupLibrary.LyricLine] = []
        var start = 0.0
        var silent = true
        for (i, block) in recipe.blocks.enumerated() {
            let length = Double(block.bars * 4)
            defer { start += length }
            guard block.sings else {
                // Nothing sung for a while: the line before goes away.
                if !silent { lines.append((recipe.time(ofBeat: start), "", nil)) }
                silent = true
                continue
            }
            let from = Double(block.beat), to = from + length / recipe.beats
            let blockStart = start
            func moved(_ time: TimeInterval) -> TimeInterval {
                let beat = min(to, max(from, analysis.beat(at: time - lyrics.offset)))
                return recipe.time(ofBeat: blockStart + (beat - from) * recipe.beats)
            }
            func words(_ line: LyricsLine) -> [WordTiming]? {
                timings[line.id]?.map { WordTiming(start: moved($0.start), end: moved($0.end)) }
            }
            let before = i > 0 ? recipe.blocks[i - 1] : nil
            let follows = before.map { $0.sings && abs(Double($0.beat) + Double($0.bars * 4) / recipe.beats - from) < 1 } ?? false
            // The line being sung where it comes in, if it's still going.
            if !follows, let first = beats.lastIndex(where: { $0 < from - 0.5 }), !lyrics.lines[first].text.isEmpty {
                let end = first + 1 < beats.count ? beats[first + 1] : from
                if end > from + 2 { lines.append((recipe.time(ofBeat: start), lyrics.lines[first].text, words(lyrics.lines[first]))) }
            }
            for (k, line) in lyrics.lines.enumerated() where beats[k] >= from - 0.5 && beats[k] < to - 0.5 {
                lines.append((moved(line.time), line.text, words(line)))
            }
            silent = false
        }
        return lines
    }
}

// MARK: - Adding one

/// Adds the remix to the library: its cover and its name.
struct RemixSaveSheet: View {
    let model: RemixModel

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var selection: RemixCoverStyle? = .tones
    @State private var covers = RemixCovers()
    @State private var photoItem: PhotosPickerItem?
    @State private var saving = false
    @State private var failed = false
    /// This remix already in the library: updated, or a second one added.
    @State private var existing: Song?
    @State private var asksHowToAdd = false
    @FocusState private var editingTitle: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                cover
                    .frame(maxHeight: .infinity)
                VStack(spacing: 4) {
                    TextField("Title", text: $title)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .submitLabel(.done)
                        .focused($editingTitle)
                        .lineLimit(1)
                    Text((model.song?.artist ?? "").artistDisplay)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                RemixCoverChoices(covers: covers, selection: $selection, photoItem: $photoItem)
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 20)
            .safeAreaInset(edge: .bottom) { addButton }
            .navigationTitle("Add to Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                        .disabled(saving)
                }
            }
        }
        .tint(.white)
        .environment(\.colorScheme, .dark)
        .presentationBackground(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))
        .presentationDetents([.large])
        .interactiveDismissDisabled(saving)
        .onAppear {
            guard title.isEmpty else { return }
            if let look = model.look {
                selection = look.style
                covers.recall(look)
            }
            existing = model.inLibrary()
            title = model.title(updating: existing)
        }
        .task {
            guard let song = model.song, let style = model.style else { return }
            let levels = model.overview(200)
            await covers.load(song, style: style, showing: selection) { levels }
        }
        .onChange(of: selection) { remember() }
        .onChange(of: covers.colors) { remember() }
        .onChange(of: covers.custom) { remember() }
        .alert("Couldn’t Add the Remix", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try again once the remix is ready.")
        }
    }

    /// Its video starts with the same one. A photo isn't kept.
    private func remember() {
        guard let selection, selection != .photo else { return }
        model.look = RemixCoverLook(style: selection, colors: covers.colors, custom: covers.custom)
    }

    static func square(_ item: PhotosPickerItem?) async -> UIImage? {
        guard let item, let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return nil }
        return PlaylistEditorView.squareJPEG(image).flatMap(UIImage.init(data:))
    }

    private var cover: some View {
        RemixCoverPreview(covers: covers, selection: selection)
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 300)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 22, y: 12)
            .animation(.smooth(duration: 0.3), value: selection)
            .accessibilityLabel("Cover")
    }

    private var addButton: some View {
        Button {
            if existing != nil { asksHowToAdd = true } else { add(replacing: nil) }
        } label: {
            ZStack {
                if saving {
                    HStack(spacing: 10) {
                        ProgressView(value: model.libraryProgress ?? 0)
                            .progressViewStyle(.circular)
                            .tint(.black)
                        Text("Adding…")
                    }
                    .transition(.blurReplace)
                } else {
                    Label("Add to Library", systemImage: "plus")
                        .transition(.blurReplace)
                }
            }
            .font(.headline)
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.glassProminent)
        .tint(.white)
        .disabled(saving || covers.image(selection) == nil)
        .confirmationDialog("This remix is already in your library.", isPresented: $asksHowToAdd, titleVisibility: .visible) {
            if let existing {
                Button("Update “\(existing.title)”") { add(replacing: existing) }
            }
            Button("Add as a New Remix") { add(replacing: nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Updated, it keeps its place in your playlists and its plays.")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .animation(.smooth, value: saving)
    }

    private func add(replacing old: Song?) {
        guard !saving, let selection, covers.image(selection) != nil else { return }
        editingTitle = false
        saving = true
        let typed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            guard let data = await covers.final(selection)?.jpegData(compressionQuality: 0.9) else {
                saving = false
                failed = true
                return
            }
            let song = await model.addToLibrary(title: typed.isEmpty ? model.name : typed, artwork: data, replacing: old)
            saving = false
            if song != nil { dismiss() } else { failed = true }
        }
    }
}

// MARK: - Tips

/// What the Remix screen's tips depend on.
enum RemixTips {
    @Parameter static var isReady: Bool = false

    @MainActor static func group() -> TipGroup {
        TipGroup(.firstAvailable) {
            Styles()
            Sections()
            Version()
        }
    }

    struct Styles: Tip {
        var title: Text { Text("Pick a Style") }
        var message: Text? {
            Text("The whole remix is made again, right where you are. Touch and hold any button to see what it does.")
        }
        var image: Image? { Image(systemName: "sparkles") }
        var rules: [Rule] { #Rule(RemixTips.$isReady) { $0 } }
    }

    struct Sections: Tip {
        var title: Text { Text("Change a Section") }
        var message: Text? {
            Text("Touch and hold a section to turn it into a drop, bring the voice in, or make it longer.")
        }
        var image: Image? { Image(systemName: "rectangle.split.3x1") }
        var rules: [Rule] { #Rule(RemixTips.$isReady) { $0 } }
    }

    struct Version: Tip {
        var title: Text { Text("Another Version") }
        var message: Text? { Text("The same style with other rhythms and another bass line.") }
        var image: Image? { Image(systemName: "dice") }
        var rules: [Rule] { #Rule(RemixTips.$isReady) { $0 } }
    }
}
