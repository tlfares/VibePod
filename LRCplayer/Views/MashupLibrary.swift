import PhotosUI
import SwiftUI
import UIKit

// MARK: - Mashups in the library

/// Where mashups go once added to the library: their playlist, their lyrics.
@MainActor
enum MashupLibrary {
    /// A library mashup whose two songs are still there, with the model to split them.
    static func canEdit(_ song: Song) -> Bool {
        guard let origin = song.mashup,
              SingAlongModel.shared.isInstalled else { return false }
        let library = AppModel.shared.libraryVM.libraryService
        return library.song(withID: origin.vocals) != nil && library.song(withID: origin.music) != nil
    }

    /// Back on the stage, as it was added: over whatever is on screen, the player included.
    static func edit(_ song: Song) {
        guard canEdit(song) else { return }
        present { songs, close in MashupView(songs: songs, editing: song, onClose: close) }
    }

    /// The Mashup or the Remix over whatever is on screen, with the songs it can use.
    static func present<Stage: View>(_ stage: @escaping ([Song], @escaping () -> Void) -> Stage) {
        let libraryVM = AppModel.shared.libraryVM
        let all = libraryVM.songs
        Task {
            let songs = await Task.detached(priority: .userInitiated) {
                all.filter { !$0.isMade && $0.hasDecodableAudio }
            }.value
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            guard var top = (scene?.keyWindow ?? scene?.windows.first)?.rootViewController else { return }
            while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
            weak var presenter = top
            let host = UIHostingController(rootView: stage(songs) {
                presenter?.dismiss(animated: true)
            }.tint(AppTint.gamesColor)
                .environment(\.appServicesStorage, AppServices(libraryVM: libraryVM, playerVM: AppModel.shared.playerVM, router: AppRouter(), importService: AppModel.shared.importService))
                .environmentObject(libraryVM))
            // A stage of its own, like the player.
            host.modalPresentationStyle = .fullScreen
            host.overrideUserInterfaceStyle = .dark
            top.present(host, animated: true)
        }
    }

    /// One of a mashup's two songs, if it's still in the library.
    static func song(of origin: MashupOrigin, side: MashupClipSide) -> Song? {
        AppModel.shared.libraryVM.libraryService.song(withID: side == .vocals ? origin.vocals : origin.music)
    }

    private static var readSpeeds: [UUID: Double] = [:]

    /// How fast a mashup's voice plays against its own song: kept since
    /// mashups keep it, read back from the lyrics for the first ones.
    static func vocalsSpeed(of song: Song) -> Double {
        guard let origin = song.mashup else { return 1 }
        if let speed = origin.speed { return speed }
        guard origin.settings.tempoMatch else { return 1 }
        if let speed = readSpeeds[song.id] { return speed }
        let speed = speedFromLyrics(of: song, origin: origin) ?? 1
        readSpeeds[song.id] = speed
        return speed
    }

    /// The mashup's lines were the voice's, moved: a line sung at `τ` is
    /// heard at `t` with `τ = (t + trimStart − offset) × speed`. The line
    /// furthest in gives the speed, the others check it.
    private static func speedFromLyrics(of song: Song, origin: MashupOrigin) -> Double? {
        guard let vocals = self.song(of: origin, side: .vocals),
              let mineURL = song.resolvedLyricsFileURL(), let mine = LRCParser.parse(url: mineURL),
              let sourceURL = AppModel.shared.libraryVM.libraryService.resolvedLyricsURL(for: vocals),
              let source = LRCParser.parse(url: sourceURL) else { return nil }
        let shift = (origin.settings.trimStart ?? 0) - origin.settings.offset
        func key(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        // The first line may have been cut into: left out.
        let heard = mine.lines.dropFirst().filter { !$0.isInstrumentalGap }.map { (time: $0.time - mine.offset + shift, text: key($0.text)) }
        let sung = source.lines.filter { !$0.isInstrumentalGap }.map { (time: $0.time - source.offset, text: key($0.text)) }
        guard let last = heard.last, last.time > 5 else { return nil }
        var best: (speed: Double, matches: Int)?
        for line in sung where line.text == last.text {
            let speed = line.time / last.time
            guard (0.79...1.26).contains(speed) else { continue }
            let matches = heard.filter { h in sung.contains { $0.text == h.text && abs($0.time - h.time * speed) < 0.08 } }.count
            if matches > (best?.matches ?? 0) { best = (speed, matches) }
        }
        guard let best, best.matches >= max(2, heard.count / 2) else { return nil }
        // Within a hair of its own pace: not sped up.
        return abs(best.speed - 1) < 0.004 ? 1 : best.speed
    }

    /// The vocals' lyrics on the mashup's clock: sung `offset` in, at
    /// `speed`, from `range`'s start. Their word timings come along.
    static func writeLyrics(for song: Song, from vocals: Song, offset: TimeInterval, speed: Double, range: ClosedRange<TimeInterval>, library: LibraryService) -> String? {
        guard let source = library.resolvedLyricsURL(for: vocals),
              let lyrics = LRCParser.parse(url: source), lyrics.hasTimedLyrics, speed > 0 else { return nil }
        let timings = WordSyncStore.load(for: vocals.id, lyrics: lyrics)
        // Lyrics time = audio time + offset; heard `offset` in, at `speed`.
        func moved(_ time: TimeInterval) -> TimeInterval {
            offset + (time - lyrics.offset) / speed - range.lowerBound
        }
        let length = range.upperBound - range.lowerBound
        var lines: [LyricLine] = []
        for (index, line) in lyrics.lines.enumerated() {
            let time = moved(line.time)
            guard time < length - 0.5 else { break }
            if time < 0 {
                // The line being sung where it starts, if it's still going.
                let next = index + 1 < lyrics.lines.count ? moved(lyrics.lines[index + 1].time) : length
                guard next > 0.6, !line.text.isEmpty else { continue }
                let words = timings[line.id]?.map { WordTiming(start: max(0, moved($0.start)), end: max(0, moved($0.end))) }
                lines = [(0, line.text, words)]
                continue
            }
            let words = timings[line.id]?.map { WordTiming(start: moved($0.start), end: moved($0.end)) }
            lines.append((time, line.text, words))
        }
        return store(lines, for: song, folder: "Mashups", library: library)
    }

    typealias LyricLine = (time: TimeInterval, text: String, words: [WordTiming]?)

    /// A made song's own lyrics, with their word timings.
    static func store(_ lines: [LyricLine], for song: Song, folder name: String, library: LibraryService) -> String? {
        guard lines.contains(where: { !$0.text.isEmpty }) else { return nil }

        func stamp(_ time: TimeInterval) -> String {
            let centiseconds = Int((max(0, time) * 100).rounded())
            return String(format: "[%02d:%02d.%02d]", centiseconds / 6000, (centiseconds / 100) % 60, centiseconds % 100)
        }
        var content = "[ti:\(song.title)]\n[ar:\(song.artist)]\n[al:\(song.album)]\n"
        content += lines.map { stamp($0.time) + $0.text }.joined(separator: "\n")
        let folder = library.lyricsDirectory.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = library.ownLyricsURL(for: song, in: folder)
        guard (try? content.write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }

        // Word sync carried over (on the file as it parses back).
        if lines.contains(where: { $0.words != nil }), let parsed = LRCParser.parse(url: url) {
            var byStamp: [String: [WordTiming]] = [:]
            for line in lines { if let words = line.words { byStamp[stamp(line.time) + line.text] = words } }
            let words = parsed.lines.map { byStamp[stamp($0.time) + $0.text] ?? [] }
            try? WordSyncStore.save(words, for: song.id, lyrics: parsed)
        }
        return library.storedLyricsPath(for: url.path)
    }

    /// `old`'s file rewritten: moved over the old one, so a queue holding
    /// it plays the new one. Nothing's left of its lyrics.
    static func replaceFile(of old: Song, with rendered: URL) -> Song? {
        let manager = FileManager.default
        let target = old.playableFileURL
        var song = old
        do {
            if manager.fileExists(atPath: target.path) {
                _ = try manager.replaceItemAt(target, withItemAt: rendered)
            } else {
                try manager.moveItem(at: rendered, to: target)
            }
        } catch {
            // Kept where it was rendered, under a name of its own.
            let kept = rendered.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).m4a")
            guard (try? manager.moveItem(at: rendered, to: kept)) != nil else {
                try? manager.removeItem(at: rendered)
                return nil
            }
            try? manager.removeItem(at: target)
            song.fileURL = kept
        }
        song.fileSize = (try? manager.attributesOfItem(atPath: song.playableFileURL.path)[.size] as? Int64) ?? 0
        song.format = "AAC"
        if let lyrics = AppModel.shared.libraryService.resolvedLyricsURL(for: old) { try? manager.removeItem(at: lyrics) }
        LyricsKindCache.invalidate(storedPath: old.lrcFilePath)
        WordSyncStore.delete(for: old.id)
        LyricsSingerStore.delete(for: old.id)
        return song
    }

    /// A song whose sound changed: its cover, and its measures to be taken again.
    static func forgetMeasures(of song: Song, artwork: Data) {
        ArtworkStore.replace(artwork, for: [song.id])
        VocalsCache.remove(song.id)
        LibrarySoundAnalysis.shared.forget(song.id)
        Task { await AutoMixAnalyzer.shared.forget(song.id) }
    }
}

extension MashupClipSource {
    /// From a bar before the voice comes in to two bars after it's gone,
    /// on the music's beats (the whole mashup if it can't tell).
    func suggestedTrim() -> ClosedRange<TimeInterval> {
        let whole = 0...max(0, duration)
        let period = music.beats.map { $0.period > 0.2 ? $0.period : 0.5 } ?? 0.5
        var first: TimeInterval?
        var last: TimeInterval?
        let sung = lines.indices.filter { lines[$0].text.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false }
        if let a = sung.first, let b = sung.last {
            first = lines[a].start
            let next = b + 1 < lines.count ? lines[b + 1].start : lines[b].start + 5
            last = min(next, lines[b].start + 8)
        } else {
            // No lyrics: where the voice is heard.
            let values = vocals.bars.filter { $0 > 0 }.sorted()
            if !values.isEmpty {
                let threshold = values[Int(Double(values.count - 1) * 0.9)] * 0.2
                var time = 0.0
                while time < duration {
                    if level(vocals, at: time) > threshold {
                        if first == nil { first = time }
                        last = time
                    }
                    time += 0.1
                }
            }
        }
        guard let first, let last, last > first else { return whole }
        var start = beat(atOrBefore: first - 4 * period)
        var end = beat(near: last + 8 * period)
        if start < period { start = 0 }
        if end > duration - period { end = duration }
        guard end - start >= 5 else { return whole }
        return start...end
    }

    /// A start or an end on the music's beats (or the mashup's very start
    /// or end when it's close).
    func snapped(_ time: TimeInterval) -> TimeInterval {
        let period = music.beats.map { $0.period > 0.2 ? $0.period : 0.5 } ?? 0.5
        if time < period / 2 { return 0 }
        if time > duration - period / 2 { return duration }
        return min(max(0, beat(near: time)), duration)
    }
}

// MARK: - Adding one

/// The cover a mashup gets in the library.
enum MashupCoverStyle: Hashable, CaseIterable {
    /// Both covers as on the Mashup screen, on its background.
    case duo
    /// The two covers cut along the diagonal.
    case blend
    /// The title big on both covers' colors.
    case poster
    /// The vocals' cover as a sleeve, the record out of it on the music's.
    case vinyl
    /// Half of each cover, side by side.
    case halves
    /// Each cover twice, corner to corner.
    case mosaic
    /// A photo from the library.
    case photo

    /// Drawn from both songs' covers, in this order.
    static let drawn: [MashupCoverStyle] = [.blend, .poster, .vinyl, .halves, .mosaic]

    var name: LocalizedStringKey {
        switch self {
        case .duo: "Duo"
        case .blend: "Blend"
        case .poster: "Poster"
        case .vinyl: "Vinyl"
        case .halves: "Halves"
        case .mosaic: "Mosaic"
        case .photo: "Photo"
        }
    }
}

/// The covers a mashup can get, drawn from its two songs' covers.
struct MashupCoverSet: Sendable {
    var covers: [MashupCoverStyle: UIImage] = [:]
    /// Both covers' colors, for the poster's title to go on.
    var backdrop: UIImage?

    /// The covers' side in the library, in pixels.
    static let side: CGFloat = 1000

    /// Every style but the photo and the poster (it follows, with its
    /// title). `duo`: the Mashup screen's, where it's open.
    @MainActor static func draw(vocals: Song, music: Song, duo: MashupClipSource? = nil) async -> MashupCoverSet {
        // Bigger covers than the screen's, for a cover of its own.
        let vocalsCover = await ArtworkImageCache.shared.image(for: vocals.artworkSource, points: 300)
        let musicCover = await ArtworkImageCache.shared.image(for: music.artworkSource, points: 300)
        let first = vocalsCover ?? duo?.vocals.cover
        let second = musicCover ?? duo?.music.cover
        let source = duo ?? MashupClipSource.still(vocals: vocals, music: music, vocalsCover: first, musicCover: second)
        let side = side
        return await Task.detached(priority: .userInitiated) {
            var set = MashupCoverSet()
            let pixels = Int(side)
            let both = MashupCoverArt.Covers(vocals: MashupCoverArt.bitmap(first), music: MashupCoverArt.bitmap(second))
            let colors = MashupCoverArt.backdrop(both, side: pixels)
            set.covers[.duo] = MashupClipRenderer.duoArtwork(source, side: side)
            set.covers[.blend] = MashupClipRenderer.blendArtwork(vocals: first, music: second, side: side)
            set.covers[.vinyl] = MashupCoverArt.vinyl(both, side: pixels, backdrop: colors).map { UIImage(cgImage: $0) }
            set.covers[.halves] = MashupCoverArt.halves(both, side: pixels).map { UIImage(cgImage: $0) }
            set.covers[.mosaic] = MashupCoverArt.mosaic(both, side: pixels).map { UIImage(cgImage: $0) }
            set.backdrop = colors.map { UIImage(cgImage: $0) }
            return set
        }.value
    }

    /// The poster: the title big on `backdrop`.
    static func poster(on backdrop: UIImage, title: String, artists: String) async -> UIImage? {
        let label = String(localized: "Mashup")
        let side = Int(side)
        return await Task.detached(priority: .userInitiated) {
            MashupCoverArt.title(backdrop: backdrop.cgImage, label: label, title: title, artists: artists, side: side)
                .map { UIImage(cgImage: $0) }
        }.value
    }

    /// Both songs' artists, once if it's the same.
    static func artists(_ vocals: String, _ music: String) -> String {
        vocals == music ? vocals : "\(vocals) × \(music)"
    }
}

extension MashupClipSource {
    /// Just what a still cover needs: the songs, their covers and colors.
    @MainActor static func still(vocals: Song, music: Song, vocalsCover: UIImage?, musicCover: UIImage?) -> MashupClipSource {
        func lane(_ song: Song, role: MashupModel.Role, cover: UIImage?) -> Lane {
            Lane(symbol: role.symbol, title: song.title, artist: song.artist, cover: cover, bars: [], fallback: [],
                 start: 0, stretch: 1, beats: nil, color: UIColor(MashupModel.colors(for: song).0))
        }
        return MashupClipSource(
            vocals: lane(vocals, role: .vocals, cover: vocalsCover),
            music: lane(music, role: .music, cover: musicCover),
            top: UIColor(MashupModel.colors(for: vocals).1),
            bottom: UIColor(MashupModel.colors(for: music).1),
            lines: [],
            duration: 0,
            mix: MashupStage.Mix(),
            name: "\(vocals.title) × \(music.title)"
        )
    }
}

/// The covers to choose from, on one line, scrolled across when they
/// don't fit; the photo last, from the library.
struct MashupCoverChoices: View {
    let covers: [MashupCoverStyle: UIImage]
    @Binding var selection: MashupCoverStyle?
    @Binding var photoItem: PhotosPickerItem?
    /// false: one of the songs is gone, only a photo can be chosen.
    var drawsFromSongs = true

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal) {
                row
                    .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)
            .padding(.horizontal, -20)
        }
    }

    private var row: some View {
        // Made here: the picker's label is built off the main actor.
        let photoTile = thumbnail(.photo)
        return HStack(alignment: .top, spacing: 18) {
            if drawsFromSongs {
                choice(.duo)
                ForEach(MashupCoverStyle.drawn, id: \.self) { option in
                    choice(option)
                }
            }
            PhotosPicker(selection: $photoItem, matching: .images) {
                photoTile
            }
            .buttonStyle(.plain)
            .accessibilityLabel(covers[.photo] == nil ? Text("Choose Photo…") : Text("Choose Another Photo…"))
        }
    }

    private func choice(_ option: MashupCoverStyle) -> some View {
        Button {
            withAnimation(.smooth) { selection = option }
        } label: {
            thumbnail(option)
        }
        .buttonStyle(.plain)
        .disabled(covers[option] == nil)
        .accessibilityLabel(Text(option.name))
        .accessibilityAddTraits(selection == option ? .isSelected : [])
    }

    private func thumbnail(_ option: MashupCoverStyle) -> some View {
        MashupCoverTile(image: covers[option], name: option.name, isSelected: selection == option, isPhoto: option == .photo)
    }
}

/// One of the covers to choose from, its name under it.
struct MashupCoverTile: View {
    let image: UIImage?
    let name: LocalizedStringKey
    let isSelected: Bool
    let isPhoto: Bool

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .transition(.opacity)
                } else {
                    Color.primary.opacity(0.08)
                    if isPhoto {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(3)
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.primary, lineWidth: 2.5)
                    .opacity(isSelected ? 1 : 0)
            }
            Text(name)
                .font(.caption)
                .fontWeight(isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        }
        .contentShape(Rectangle())
        .animation(.smooth(duration: 0.25), value: image == nil)
    }
}

/// Another cover for a mashup of the library: one drawn from its songs'
/// covers, as when it was added, or a photo. Opened from its Info.
struct MashupCoverPicker: View {
    let song: Song
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var covers: [MashupCoverStyle: UIImage] = [:]
    @State private var backdrop: UIImage?
    @State private var selection: MashupCoverStyle?
    @State private var photoItem: PhotosPickerItem?
    @State private var songsGone = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                preview
                VStack(spacing: 3) {
                    Text(song.title.titleDisplay)
                        .font(.headline)
                    Text(song.artist.artistDisplay)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                MashupCoverChoices(covers: covers, selection: $selection, photoItem: $photoItem, drawsFromSongs: !songsGone)
                if songsGone {
                    Text("One of its songs is no longer in your library: only a photo can be chosen.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .navigationTitle("Cover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use", systemImage: "checkmark", action: save)
                        .disabled(selection.flatMap { covers[$0] } == nil)
                }
            }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let image = UIImage(data: data),
                          let square = PlaylistEditorView.squareJPEG(image).flatMap(UIImage.init(data:)) else { return }
                    withAnimation(.smooth) {
                        covers[.photo] = square
                        selection = .photo
                    }
                }
            }
            .task { await prepare() }
            .task(id: backdrop != nil) {
                guard let backdrop else { return }
                let poster = await MashupCoverSet.poster(on: backdrop, title: song.title, artists: song.artist)
                withAnimation(.smooth) { covers[.poster] = poster }
            }
            .sensoryFeedback(.selection, trigger: selection)
        }
    }

    private var preview: some View {
        Group {
            if let selection, let image = covers[selection] {
                Image(uiImage: image).resizable()
            } else {
                ArtworkImage(source: song.artworkSource, cornerRadius: 0, points: 220)
            }
        }
        .frame(width: 220, height: 220)
        .clipShape(.rect(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
        .id(selection)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
        .animation(.smooth(duration: 0.35), value: selection)
    }

    private func prepare() async {
        guard covers.isEmpty else { return }
        guard let origin = song.mashup,
              let vocals = libraryVM.song(withID: origin.vocals),
              let music = libraryVM.song(withID: origin.music) else {
            songsGone = true
            return
        }
        let set = await MashupCoverSet.draw(vocals: vocals, music: music)
        withAnimation(.smooth) {
            covers.merge(set.covers) { _, new in new }
        }
        backdrop = set.backdrop
    }

    private func save() {
        guard let selection, let data = covers[selection]?.jpegData(compressionQuality: 0.9) else { return }
        ArtworkStore.replaceByHand(data, for: [song.id])
        libraryVM.objectWillChange.send()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
    }
}

/// Adds the mashup to the library: its cover, its name, where it starts
/// and ends (the moment playing while it's chosen).
struct MashupSaveSheet: View {
    let model: MashupModel

    @Environment(\.dismiss) private var dismiss
    @State private var source: MashupClipSource?
    @State private var overview: [ClipRange.Column] = []
    @State private var title = ""
    @State private var style: MashupCoverStyle = .duo
    @State private var covers: [MashupCoverStyle: UIImage] = [:]
    /// Both covers' colors, for the poster's title to go on.
    @State private var backdrop: UIImage?
    @State private var photoItem: PhotosPickerItem?
    @State private var range: ClosedRange<TimeInterval> = 0...0
    @State private var suggestion: ClosedRange<TimeInterval>?
    @State private var dragging: MashupTrimRange.Handle?
    @State private var pausedByUser = false
    @State private var wasPlaying = false
    @State private var saving = false
    @State private var failed = false
    /// The same mashup already in the library: updated, or a second one added.
    @State private var existing: Song?
    @State private var asksHowToAdd = false
    @FocusState private var editingTitle: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                coverPreview
                    .frame(maxHeight: .infinity)
                titleField
                coverChoices
                if let source {
                    trimSection(source)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 12)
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
        // Opaque, as a full-height sheet: the Mashup screen's colors don't
        // tint it through the glass.
        .presentationBackground(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))
        .presentationDetents([.large])
        .interactiveDismissDisabled(saving)
        .onAppear(perform: prepare)
        .onDisappear {
            if !wasPlaying { model.pausePlayback() }
        }
        .task {
            // What goes in the library, again and again while it's chosen.
            while true {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard source != nil, dragging == nil, !pausedByUser, !saving else { continue }
                let time = model.displayTime
                if !model.isPlaying || time >= range.upperBound - 0.02 || time < range.lowerBound - 0.3 {
                    model.play(from: range.lowerBound)
                }
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data),
                      let square = PlaylistEditorView.squareJPEG(image).flatMap(UIImage.init(data:)) else { return }
                withAnimation(.smooth) {
                    covers[.photo] = square
                    style = .photo
                }
            }
        }
        .task(id: PosterKey(title: cleanTitle, artists: artists, ready: backdrop != nil)) {
            await drawPoster()
        }
        .sensoryFeedback(.selection, trigger: range)
        .sensoryFeedback(.selection, trigger: style)
        .alert("Couldn’t Add the Mashup", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try again once the songs are ready.")
        }
    }

    // MARK: Cover

    private func image(for style: MashupCoverStyle) -> UIImage? {
        covers[style]
    }

    private struct PosterKey: Equatable {
        var title: String
        var artists: String
        var ready: Bool
    }

    /// The poster again with the title as it's typed, a moment after.
    private func drawPoster() async {
        guard let backdrop else { return }
        if covers[.poster] != nil {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        let poster = await MashupCoverSet.poster(on: backdrop, title: cleanTitle, artists: artists)
        guard !Task.isCancelled, let poster else { return }
        covers[.poster] = poster
    }

    private var coverPreview: some View {
        ZStack {
            if let image = image(for: style) {
                Image(uiImage: image)
                    .resizable()
                    .transition(.opacity)
                    .id(style)
            } else {
                Color.white.opacity(0.08)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 260)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            Image(systemName: "play.fill")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 60, height: 60)
                .glassEffect(.regular, in: Circle())
                .opacity(pausedByUser ? 1 : 0)
                .scaleEffect(pausedByUser ? 1 : 0.8)
                .animation(.smooth(duration: 0.25), value: pausedByUser)
        }
        .shadow(color: .black.opacity(0.35), radius: 22, y: 12)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            editingTitle = false
            pausedByUser.toggle()
            if pausedByUser {
                model.pausePlayback()
            } else {
                model.play(from: range.lowerBound)
            }
        }
        .animation(.smooth(duration: 0.3), value: style)
        .accessibilityElement()
        .accessibilityLabel("Cover")
        .accessibilityHint("Plays or pauses the mashup.")
        .accessibilityAddTraits(.isButton)
    }

    private var coverChoices: some View {
        MashupCoverChoices(
            covers: covers,
            selection: Binding(get: { style }, set: { if let picked = $0 { style = picked } }),
            photoItem: $photoItem
        )
    }

    // MARK: Title

    private var titleField: some View {
        VStack(spacing: 4) {
            TextField("Title", text: $title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .submitLabel(.done)
                .focused($editingTitle)
                .lineLimit(1)
            if source != nil {
                Text(verbatim: artists)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var artists: String {
        guard let source else { return "" }
        return MashupCoverSet.artists(source.vocals.artist, source.music.artist)
    }

    private var cleanTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        guard let source else { return "Mashup" }
        return "\(source.vocals.title) × \(source.music.title)"
    }

    // MARK: Start and end

    private func trimSection(_ source: MashupClipSource) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Start and End")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                if let suggestion, !Self.same(suggestion, 0...source.duration) {
                    let fits = Self.same(range, suggestion)
                    Button {
                        let target = fits ? 0...source.duration : suggestion
                        withAnimation(.smooth) { range = target }
                        pausedByUser = false
                        model.play(from: target.lowerBound)
                    } label: {
                        Group {
                            if fits {
                                Label("Whole Mashup", systemImage: "arrow.left.and.right")
                            } else {
                                Label("Fit to the Vocals", systemImage: "wand.and.sparkles")
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .transition(.blurReplace)
                    }
                    .buttonStyle(.plain)
                }
            }
            MashupTrimRange(source: source, columns: overview, model: model, range: $range, dragging: $dragging) { handle in
                pausedByUser = false
                // The end is heard as it comes; anything else from the start.
                model.play(from: handle == .end ? max(range.lowerBound, range.upperBound - 4) : range.lowerBound)
            }
            HStack {
                Text(verbatim: "\(Self.format(range.lowerBound)) – \(Self.format(range.upperBound))")
                Spacer()
                Text(verbatim: Self.format(range.upperBound - range.lowerBound))
            }
            .font(.footnote.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.6))
        }
    }

    private static func same(_ a: ClosedRange<TimeInterval>, _ b: ClosedRange<TimeInterval>) -> Bool {
        abs(a.lowerBound - b.lowerBound) < 0.01 && abs(a.upperBound - b.upperBound) < 0.01
    }

    static func format(_ time: TimeInterval) -> String {
        Duration.seconds(max(0, time).rounded()).formatted(.time(pattern: .minuteSecond))
    }

    // MARK: Adding

    private var addButton: some View {
        Button {
            if existing != nil {
                asksHowToAdd = true
            } else {
                add(replacing: nil)
            }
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
        .disabled(saving || source == nil || image(for: style) == nil)
        .confirmationDialog("This mashup is already in your library.", isPresented: $asksHowToAdd, titleVisibility: .visible) {
            if let existing {
                Button("Update “\(existing.title)”") { add(replacing: existing) }
            }
            Button("Add as a New Mashup") { add(replacing: nil) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Updated, it keeps its place in your playlists and its plays.")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .animation(.smooth, value: saving)
    }

    private func add(replacing old: Song?) {
        guard !saving, let image = image(for: style), let data = image.jpegData(compressionQuality: 0.9) else { return }
        editingTitle = false
        saving = true
        let title = cleanTitle
        let range = range
        Task {
            let song = await model.addToLibrary(title: title, artwork: data, range: range, replacing: old)
            saving = false
            if song != nil {
                dismiss()
            } else {
                failed = true
            }
        }
    }

    // MARK: Preparing

    private func prepare() {
        guard source == nil, let source = model.clipSource() else { return }
        wasPlaying = model.isPlaying
        self.source = source
        overview = ClipRange.overview(source)
        // Already in the library (reopened from it, or made again): its name.
        existing = model.inLibrary()
        title = existing?.title ?? "\(source.vocals.title) × \(source.music.title)"

        let suggested = source.suggestedTrim()
        suggestion = suggested
        // Where it was cut last time; otherwise around the voice.
        range = model.isTrimmed ? model.trimmed : suggested
        model.play(from: range.lowerBound)

        guard let vocals = model.vocals?.song, let music = model.music?.song else { return }
        Task {
            let set = await MashupCoverSet.draw(vocals: vocals, music: music, duo: source)
            covers.merge(set.covers) { _, new in new }
            // The poster follows, with the title.
            backdrop = set.backdrop
        }
    }
}

/// The whole mashup at a glance, what goes in the library framed: drag
/// either edge or the frame itself (they snap to the music's beats), or
/// touch outside to bring the nearest edge there.
struct MashupTrimRange: View {
    enum Handle {
        case start, end, both
    }

    let source: MashupClipSource
    let columns: [ClipRange.Column]
    let model: MashupModel
    @Binding var range: ClosedRange<TimeInterval>
    @Binding var dragging: Handle?
    let onCommit: (Handle) -> Void

    @State private var grabbed: (handle: Handle, from: ClosedRange<TimeInterval>)?

    /// Shorter than that isn't a song.
    private static let minimum: TimeInterval = 5
    /// How far from an edge a touch still takes it, in points.
    private static let reach: CGFloat = 24
    /// Room for the grips at the very start and end.
    private static let inset: CGFloat = 6

    private func x(_ time: TimeInterval, width: CGFloat) -> CGFloat {
        Self.inset + CGFloat(time / max(source.duration, 0.001)) * (width - 2 * Self.inset)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            Canvas { context, size in
                draw(in: &context, size: size)
            }
            .overlay(alignment: .topLeading) {
                if dragging == nil {
                    playhead(width: width, height: proxy.size.height)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in drag(value, width: width) }
                    .onEnded { _ in
                        let handle = grabbed?.handle ?? .both
                        grabbed = nil
                        dragging = nil
                        onCommit(handle)
                    }
            )
        }
        .frame(height: 64)
        .accessibilityElement()
        .accessibilityLabel("Start")
        .accessibilityValue(Text(verbatim: MashupSaveSheet.format(range.lowerBound)))
        .accessibilityAdjustableAction { direction in move(.start, by: direction == .increment ? 1 : -1) }
        .accessibilityAction(named: Text("End Later")) { move(.end, by: 1) }
        .accessibilityAction(named: Text("End Earlier")) { move(.end, by: -1) }
    }

    /// A bar later or earlier, for VoiceOver.
    private func move(_ handle: Handle, by bars: Double) {
        let period = source.music.beats.map { $0.period > 0.2 ? $0.period : 0.5 } ?? 0.5
        let step = 4 * period * bars
        if handle == .start {
            let start = min(max(0, source.snapped(range.lowerBound + step)), range.upperBound - Self.minimum)
            range = max(0, start)...range.upperBound
        } else {
            let end = max(min(source.duration, source.snapped(range.upperBound + step)), range.lowerBound + Self.minimum)
            range = range.lowerBound...min(source.duration, end)
        }
        onCommit(handle)
    }

    /// Where the moment playing is, going through the frame.
    private func playhead(width: CGFloat, height: CGFloat) -> some View {
        let duration = source.duration
        let start = range.lowerBound
        let end = range.upperBound
        return TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !model.isPlaying)) { _ in
            let time = model.displayTime
            let shown = duration > 0 && time >= start - 0.05 && time <= end + 0.05
            let x0 = x(start, width: width)
            let x1 = x(end, width: width)
            // Inside the frame, between its grips.
            let x = min(max(x(time, width: width), x0 + 8), max(x0 + 8, x1 - 8))
            Capsule()
                .fill(.white)
                .frame(width: 2, height: max(0, height - 16))
                .shadow(color: .black.opacity(0.3), radius: 2)
                .position(x: x, y: height / 2)
                .opacity(shown ? 1 : 0)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func drag(_ value: DragGesture.Value, width: CGFloat) {
        guard width > 0, source.duration > Self.minimum else { return }
        let duration = source.duration
        let perPoint = duration / Double(max(1, width - 2 * Self.inset))
        if grabbed == nil {
            let x0 = self.x(range.lowerBound, width: width)
            let x1 = self.x(range.upperBound, width: width)
            let x = value.startLocation.x
            let touched = min(max(0, Double(x - Self.inset) * perPoint), duration)
            let handle: Handle
            var from = range
            if abs(x - x0) <= Self.reach, abs(x - x0) <= abs(x - x1) {
                handle = .start
            } else if abs(x - x1) <= Self.reach {
                handle = .end
            } else if x > x0, x < x1 {
                handle = .both
            } else if x < x0 {
                // Outside: the nearest edge comes there.
                handle = .start
                from = touched...range.upperBound
            } else {
                handle = .end
                from = range.lowerBound...max(range.lowerBound, touched)
            }
            grabbed = (handle, from)
            dragging = handle
        }
        guard let grabbed else { return }
        let delta = Double(value.translation.width) * perPoint
        let from = grabbed.from
        var start = range.lowerBound
        var end = range.upperBound
        switch grabbed.handle {
        case .start:
            start = min(source.snapped(from.lowerBound + delta), end - Self.minimum)
        case .end:
            end = max(source.snapped(from.upperBound + delta), start + Self.minimum)
        case .both:
            let length = from.upperBound - from.lowerBound
            start = source.snapped(min(max(0, from.lowerBound + delta), duration - length))
            end = min(duration, start + length)
            if end - start < length - 0.001 { start = max(0, end - length) }
        }
        start = max(0, start)
        end = min(duration, max(end, start + Self.minimum))
        let new = start...end
        if abs(new.lowerBound - range.lowerBound) > 0.001 || abs(new.upperBound - range.upperBound) > 0.001 {
            range = new
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        guard !columns.isEmpty, source.duration > 0 else { return }
        let inner = size.width - 2 * Self.inset
        let step = inner / CGFloat(columns.count)
        let barWidth = max(1.5, step * 0.55)
        let x0 = x(range.lowerBound, width: size.width)
        let x1 = x(range.upperBound, width: size.width)
        let room = size.height - 18
        var musicIn = Path(), musicOut = Path(), vocalsIn = Path(), vocalsOut = Path()
        for (i, column) in columns.enumerated() {
            let x = Self.inset + (CGFloat(i) + 0.5) * step
            let inside = x >= x0 && x <= x1
            let musicHeight = max(3, CGFloat(column.music) * room)
            let music = Path(roundedRect: CGRect(x: x - barWidth / 2, y: size.height / 2 - musicHeight / 2, width: barWidth, height: musicHeight), cornerRadius: barWidth / 2)
            if inside { musicIn.addPath(music) } else { musicOut.addPath(music) }
            guard column.vocals > 0.02 else { continue }
            let vocalsHeight = max(2, CGFloat(column.vocals) * room * 0.8)
            let thin = barWidth * 0.6
            let vocals = Path(roundedRect: CGRect(x: x - thin / 2, y: size.height / 2 - vocalsHeight / 2, width: thin, height: vocalsHeight), cornerRadius: thin / 2)
            if inside { vocalsIn.addPath(vocals) } else { vocalsOut.addPath(vocals) }
        }
        let musicColor = Color(uiColor: source.music.color)
        let vocalsColor = Color(uiColor: source.vocals.color)
        context.fill(musicOut, with: .color(musicColor.opacity(0.18)))
        context.fill(vocalsOut, with: .color(vocalsColor.opacity(0.3)))
        context.fill(musicIn, with: .color(musicColor.opacity(0.5)))
        context.fill(vocalsIn, with: .color(vocalsColor))
        let window = CGRect(x: x0 - 1.25, y: 0, width: max(x1 - x0, 12) + 2.5, height: size.height).insetBy(dx: 1.25, dy: 1.25)
        let frame = Path(roundedRect: window, cornerRadius: 10, style: .continuous)
        context.fill(frame, with: .color(.white.opacity(0.06)))
        context.stroke(frame, with: .color(.white), lineWidth: 2.5)
        // A grip on each edge, the one held a little larger.
        for (edge, x) in [(Handle.start, window.minX), (Handle.end, window.maxX)] {
            let held = dragging == edge
            let height: CGFloat = held ? 32 : 26
            let grip = CGRect(x: x - 4.5, y: size.height / 2 - height / 2, width: 9, height: height)
            context.fill(Path(roundedRect: grip, cornerRadius: 4.5, style: .continuous), with: .color(.white))
            let notch = CGRect(x: x - 1, y: size.height / 2 - 6, width: 2, height: 12)
            context.fill(Path(roundedRect: notch, cornerRadius: 1), with: .color(.black.opacity(0.3)))
        }
    }
}
