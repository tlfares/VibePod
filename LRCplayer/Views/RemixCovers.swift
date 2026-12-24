import PhotosUI
import SwiftUI

// MARK: - Styles

/// In the order they're offered.
enum RemixCoverStyle: Hashable, CaseIterable {
    // The cover in other colours.
    case tones, neon, halftone, wave, sunset, lettering
    // The cover out of shape.
    case rings, glass, kaleidoscope, melt, glitch, slices, echo
    // The cover on something else, or as it is.
    case cassette, vinyl, poster, original, photo

    var name: LocalizedStringKey {
        switch self {
        case .tones: "Two Tones"
        case .neon: "Neon"
        case .lettering: "Lettering"
        case .rings: "Rings"
        case .sunset: "Eighties"
        case .glass: "Fluted Glass"
        case .halftone: "Halftone"
        case .echo: "Echo"
        case .cassette: "Cassette"
        case .melt: "Melt"
        case .kaleidoscope: "Kaleidoscope"
        case .wave: "Sound Wave"
        case .glitch: "Glitch"
        case .slices: "Slices"
        case .vinyl: "Vinyl"
        case .poster: "Poster"
        case .original: "Original"
        case .photo: "Photo"
        }
    }

    /// Drawn in the colours chosen; the others are left as they are.
    var takesColors: Bool { self != .original && self != .photo }
}

/// The colours a cover is drawn in.
enum RemixCoverColors: Hashable {
    /// Each style's own: the remix style's, or the cover's.
    case automatic
    case cover
    case style(RemixStyle)
    case mono
    case custom
}

extension RemixInk {
    init(dark: UIColor, light: UIColor) {
        func values(_ color: UIColor) -> SIMD3<Float> {
            var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            return SIMD3(Float(min(1, max(0, r))), Float(min(1, max(0, g))), Float(min(1, max(0, b))))
        }
        self.init(dark: values(dark), light: values(light))
    }

    /// Two tones out of one colour: bright for the lights, and for the
    /// shadows a deep one a little nearer to blue, as shadows are.
    init(from color: UIColor) {
        var (hue, saturation, brightness, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let blue = (0.68 - hue + 1.5).truncatingRemainder(dividingBy: 1) - 0.5
        let shifted = hue + max(-0.1, min(0.1, blue)) + 1
        self.init(
            dark: UIColor(hue: shifted.truncatingRemainder(dividingBy: 1), saturation: min(1, saturation * 1.15), brightness: 0.1 + 0.2 * brightness, alpha: 1),
            light: UIColor(hue: hue, saturation: saturation * 0.7, brightness: 0.8 + 0.2 * brightness, alpha: 1)
        )
    }

    static let mono = RemixInk(dark: SIMD3(repeating: 0.05), light: SIMD3(repeating: 0.97))

    var darkColor: Color { Color(.sRGB, red: Double(dark.x), green: Double(dark.y), blue: Double(dark.z)) }
    var lightColor: Color { Color(.sRGB, red: Double(light.x), green: Double(light.y), blue: Double(light.z)) }
}

extension RemixStyle {
    var ink: RemixInk { RemixInk(dark: tones.dark, light: tones.light) }
}

// MARK: - Drawing them

/// The covers a remix can get, drawn one after the other, the one shown
/// first; again when the colours change.
@MainActor @Observable final class RemixCovers {
    /// The covers' side in the library, in pixels.
    static let side = 1000

    private(set) var images: [RemixCoverStyle: UIImage] = [:]
    /// The same ones, small, for the row to choose from.
    private(set) var thumbnails: [RemixCoverStyle: UIImage] = [:]
    /// Changes when another picture is to fade in; not while a colour is
    /// being looked for, where it just follows.
    private(set) var turns: [RemixCoverStyle: Int] = [:]
    private(set) var colors = RemixCoverColors.automatic
    /// The song's cover's own two colours, if it has any.
    private(set) var coverInk: RemixInk?
    private(set) var style: RemixStyle?
    var custom = UIColor(hue: 0.55, saturation: 0.75, brightness: 0.95, alpha: 1) {
        didSet { if custom != oldValue { choose(.custom) } }
    }

    @ObservationIgnored private var art: RemixCoverArt?
    @ObservationIgnored private var artist = ""
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Chosen again as it was last time.
    func recall(_ look: RemixCoverLook) {
        custom = look.custom
        choose(look.colors)
    }

    /// The colours each picture was last drawn in.
    @ObservationIgnored private var drawn: [RemixCoverStyle: RemixInk?] = [:]
    @ObservationIgnored private var selection: RemixCoverStyle?

    /// `levels`: how loud the remix is, from start to end.
    func load(_ song: Song, style: RemixStyle, showing selection: RemixCoverStyle?, levels: @escaping @Sendable () -> [Float]) async {
        guard art == nil else { return }
        self.style = style
        self.selection = selection
        artist = song.artist
        let cover = await ArtworkImageCache.shared.image(for: song.artworkSource, points: 340)
        let own = style.ink, seed = Int(song.id.uuid.0), title = song.title, side = Self.side
        let (made, ink) = await Task.detached(priority: .userInitiated) { () -> (RemixCoverArt?, RemixInk?) in
            let image = MashupCoverArt.bitmap(cover) ?? RemixCoverArt.blank(own, side: side)
            let art = RemixCoverArt(cover: image, seed: seed, title: title, levels: levels(), side: side)
            return (art, art?.ownInk())
        }.value
        art = made
        withAnimation(.smooth) { coverInk = ink }
        draw()
    }

    func image(_ style: RemixCoverStyle?) -> UIImage? { style.flatMap { images[$0] } }

    func ink(for colors: RemixCoverColors) -> RemixInk? {
        switch colors {
        case .automatic: nil
        case .cover: coverInk
        case .style(let style): style.ink
        case .mono: .mono
        case .custom: RemixInk(from: custom)
        }
    }

    func choose(_ colors: RemixCoverColors) {
        self.colors = colors
        draw()
    }

    /// The one shown is drawn before the others.
    func show(_ style: RemixCoverStyle?) {
        selection = style
        guard let style, style.takesColors, !isCurrent(style) else { return }
        draw()
    }

    func setPhoto(_ photo: UIImage) {
        images[.photo] = photo
        thumbnails[.photo] = photo
        turns[.photo, default: 0] += 1
    }

    /// The cover as it's to be kept, in the last colours chosen.
    func final(_ style: RemixCoverStyle) async -> UIImage? {
        guard style.takesColors, !isCurrent(style), let made = await make(style, ink: ink(for: colors)) else { return images[style] }
        return made.image
    }

    func stop() { task?.cancel() }

    private func isCurrent(_ style: RemixCoverStyle) -> Bool {
        guard let last = drawn[style] else { return false }
        return !style.takesColors || last == ink(for: colors)
    }

    private func draw() {
        guard art != nil else { return }
        task?.cancel()
        let ink = ink(for: colors), follows = colors == .custom
        var order = RemixCoverStyle.allCases.filter { $0 != .photo && !isCurrent($0) }
        if let selection, let place = order.firstIndex(of: selection) { order.insert(order.remove(at: place), at: 0) }
        task = Task {
            for (i, style) in order.enumerated() {
                // A colour being looked for: the row waits until it's found.
                if i == 1, follows { try? await Task.sleep(for: .milliseconds(150)) }
                guard !Task.isCancelled, let made = await make(style, ink: ink), !Task.isCancelled else { return }
                drawn[style] = .some(ink)
                let stays = follows && images[style] != nil
                withAnimation(stays ? nil : .smooth(duration: 0.3)) {
                    images[style] = made.image
                    thumbnails[style] = made.thumbnail
                    if !stays { turns[style, default: 0] += 1 }
                }
            }
        }
    }

    private func make(_ style: RemixCoverStyle, ink: RemixInk?) async -> (image: UIImage, thumbnail: UIImage)? {
        guard let art, let own = self.style else { return nil }
        let label = own.title, artist = artist, ownInk = own.ink
        return await Task.detached(priority: .userInitiated) {
            guard let image = art.draw(style, ink: ink, own: ownInk, label: label, artist: artist).map({ UIImage(cgImage: $0) }) else { return nil }
            return (image, image.preparingThumbnail(of: CGSize(width: 180, height: 180)) ?? image)
        }.value
    }
}

extension RemixCoverArt {
    /// `own`: the remix style's colours, for the styles that can't do
    /// without; the others keep the cover's until some are chosen.
    func draw(_ style: RemixCoverStyle, ink: RemixInk?, own: RemixInk, label: String, artist: String) -> CGImage? {
        let base = ink == nil ? cover.image : tones(ink ?? own).image
        let both = MashupCoverArt.Covers(vocals: base, music: base)
        return switch style {
        case .tones: tones(ink ?? own).image
        case .neon: neon(ink ?? own)
        case .lettering: lettering(ink ?? own)
        case .rings: rings(ink)
        case .sunset: sunset(ink ?? own)
        case .glass: glass(ink)
        case .halftone: halftone(ink ?? own)
        case .echo: echo(ink)
        case .cassette: cassette(ink ?? own, backdrop: ink == nil ? MashupCoverArt.backdrop(both, side: side) : nil)
        case .melt: melt(ink)
        case .kaleidoscope: kaleidoscope(ink)
        case .wave: wave(ink ?? own)
        case .glitch: glitch(ink)
        case .slices: MashupCoverArt.slices(base, seed: seed, side: side)
        case .vinyl: MashupCoverArt.vinyl(both, side: side, backdrop: MashupCoverArt.backdrop(both, side: side))
        case .poster: MashupCoverArt.title(backdrop: MashupCoverArt.backdrop(both, side: side), label: label, title: title, artists: artist, side: side)
        case .original: cover.image
        case .photo: nil
        }
    }
}

/// The cover last chosen for a remix, the same from one sheet to the other.
struct RemixCoverLook: Equatable {
    var style: RemixCoverStyle
    var colors: RemixCoverColors
    var custom: UIColor
}

// MARK: - Choosing one

/// The cover chosen, big; it fades to another.
struct RemixCoverPreview: View {
    let covers: RemixCovers
    let selection: RemixCoverStyle?

    var body: some View {
        ZStack {
            if let selection, let image = covers.image(selection) {
                Image(uiImage: image)
                    .resizable()
                    .transition(.opacity)
                    .id("\(selection) \(covers.turns[selection] ?? 0)")
            } else {
                Color.white.opacity(0.08)
            }
        }
    }
}

/// The covers to choose from, on one line, the photo last; over them, the
/// colours they're drawn in.
struct RemixCoverChoices: View {
    let covers: RemixCovers
    @Binding var selection: RemixCoverStyle?
    @Binding var photoItem: PhotosPickerItem?
    /// false: the song is gone, only a photo can be chosen.
    var drawsFromSong = true
    /// The one it starts with, ahead of the others.
    var first: RemixCoverStyle?

    var body: some View {
        VStack(spacing: 18) {
            if drawsFromSong {
                RemixCoverColorRow(covers: covers)
                    .disabled(!canColor)
                    .opacity(canColor ? 1 : 0.3)
                    .animation(.smooth, value: canColor)
            }
            line { row }
        }
        .onChange(of: selection) { _, style in covers.show(style) }
        .onChange(of: photoItem) { _, item in
            Task {
                guard let square = await RemixSaveSheet.square(item) else { return }
                withAnimation(.smooth) {
                    covers.setPhoto(square)
                    selection = .photo
                }
            }
        }
        .onDisappear { covers.stop() }
        .sensoryFeedback(.selection, trigger: selection)
        .sensoryFeedback(.selection, trigger: covers.colors)
    }

    private var canColor: Bool { selection?.takesColors ?? true }

    private var row: some View {
        // Made here: the picker's label is built off the main actor.
        let photoTile = tile(.photo)
        return HStack(alignment: .top, spacing: 18) {
            if drawsFromSong {
                ForEach((first.map { [$0] } ?? []) + RemixCoverStyle.allCases.filter { $0 != .photo && $0 != first }, id: \.self) { option in
                    Button {
                        withAnimation(.smooth) { selection = option }
                    } label: {
                        tile(option)
                    }
                    .buttonStyle(.plain)
                    .disabled(covers.thumbnails[option] == nil)
                    .accessibilityLabel(Text(option.name))
                    .accessibilityAddTraits(selection == option ? .isSelected : [])
                }
            }
            PhotosPicker(selection: $photoItem, matching: .images) {
                photoTile
            }
            .buttonStyle(.plain)
            .accessibilityLabel(covers.thumbnails[.photo] == nil ? Text("Choose Photo…") : Text("Choose Another Photo…"))
        }
    }

    private func tile(_ option: RemixCoverStyle) -> some View {
        MashupCoverTile(image: covers.thumbnails[option], name: option.name, isSelected: selection == option, isPhoto: option == .photo)
    }
}

/// Centred where it fits, scrolled across the whole width where it doesn't.
@ViewBuilder private func line(@ViewBuilder _ content: () -> some View) -> some View {
    let content = content()
    ViewThatFits(in: .horizontal) {
        content
        ScrollView(.horizontal) {
            content
                .padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
        .padding(.horizontal, -20)
    }
}

/// Automatic, the cover's own, every remix style's, black and white, or any
/// colour.
private struct RemixCoverColorRow: View {
    let covers: RemixCovers
    @State private var picksColor = false

    var body: some View {
        line {
            HStack(spacing: 10) {
                swatch(.automatic, covers.style?.ink ?? .mono, Text("Automatic"), symbol: "sparkle")
                if let ink = covers.coverInk { swatch(.cover, ink, Text("Cover’s Colors"), symbol: "photo") }
                ForEach(RemixStyle.allCases, id: \.self) { style in
                    swatch(.style(style), style.ink, Text(verbatim: style.name))
                }
                swatch(.mono, .mono, Text("Black and White"))
                anyColor
            }
            .padding(.vertical, 1)
        }
        .sheet(isPresented: $picksColor) {
            ColorChooser(color: covers.custom) { covers.custom = $0 }
                .ignoresSafeArea()
                .presentationDetents([.height(540)])
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled)
        }
    }

    private func swatch(_ colors: RemixCoverColors, _ ink: RemixInk, _ name: Text, symbol: String? = nil) -> some View {
        Button {
            withAnimation(.smooth(duration: 0.25)) { covers.choose(colors) }
        } label: {
            RemixCoverSwatch(isSelected: covers.colors == colors, symbol: symbol) {
                TwoTones(ink: ink)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(covers.colors == colors ? .isSelected : [])
    }

    private var anyColor: some View {
        Button {
            withAnimation(.smooth(duration: 0.25)) { covers.choose(.custom) }
            picksColor = true
        } label: {
            RemixCoverSwatch(isSelected: covers.colors == .custom, symbol: "eyedropper") {
                if covers.colors == .custom {
                    TwoTones(ink: RemixInk(from: covers.custom))
                } else {
                    AngularGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink, .red], center: .center)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Choose a Color…")
        .accessibilityAddTraits(covers.colors == .custom ? .isSelected : [])
    }
}

private struct RemixCoverSwatch<Fill: View>: View {
    let isSelected: Bool
    let symbol: String?
    @ViewBuilder let fill: Fill

    var body: some View {
        fill
            .frame(width: 28, height: 28)
            .overlay {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.7), radius: 2)
                }
            }
            .clipShape(.circle)
            .overlay { Circle().strokeBorder(.primary.opacity(0.18), lineWidth: 1) }
            .padding(4)
            .overlay {
                Circle()
                    .strokeBorder(.primary, lineWidth: 2.5)
                    .opacity(isSelected ? 1 : 0)
                    .scaleEffect(isSelected ? 1 : 0.8)
            }
            .contentShape(.circle)
    }
}

/// The shadows' colour, and the lights' across the corner.
private struct TwoTones: View {
    let ink: RemixInk

    var body: some View {
        LinearGradient(stops: [.init(color: ink.lightColor, location: 0.5), .init(color: ink.darkColor, location: 0.5)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// iOS's own colour picker, telling every colour gone through.
private struct ColorChooser: UIViewControllerRepresentable {
    let color: UIColor
    let onPick: (UIColor) -> Void

    func makeUIViewController(context: Context) -> UIColorPickerViewController {
        let picker = UIColorPickerViewController()
        picker.supportsAlpha = false
        picker.selectedColor = color
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIColorPickerViewController, context: Context) { context.coordinator.onPick = onPick }
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIColorPickerViewControllerDelegate {
        var onPick: (UIColor) -> Void
        init(onPick: @escaping (UIColor) -> Void) { self.onPick = onPick }

        func colorPickerViewController(_ picker: UIColorPickerViewController, didSelect color: UIColor, continuously: Bool) { onPick(color) }
        func colorPickerViewControllerDidFinish(_ picker: UIColorPickerViewController) { picker.dismiss(animated: true) }
    }
}

// MARK: - Changing one

/// Another cover for a remix of the library. Opened from its Info.
struct RemixCoverPicker: View {
    let song: Song
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var covers = RemixCovers()
    @State private var selection: RemixCoverStyle?
    @State private var photoItem: PhotosPickerItem?
    @State private var songGone = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Group {
                    if selection != nil, covers.image(selection) != nil {
                        RemixCoverPreview(covers: covers, selection: selection)
                    } else {
                        ArtworkImage(source: song.artworkSource, cornerRadius: 0, points: 220)
                    }
                }
                .frame(width: 220, height: 220)
                .clipShape(.rect(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
                .animation(.smooth(duration: 0.35), value: selection)
                VStack(spacing: 3) {
                    Text(song.title.titleDisplay)
                        .font(.headline)
                    Text(song.artist.artistDisplay)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                RemixCoverChoices(covers: covers, selection: $selection, photoItem: $photoItem, drawsFromSong: !songGone)
                if songGone {
                    Text("Its song is no longer in your library: only a photo can be chosen.")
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
                        .disabled(saving || covers.image(selection) == nil)
                }
            }
            .onChange(of: covers.colors) {
                // A colour chosen before a style: seen on the first one.
                if selection == nil { withAnimation(.smooth) { selection = .tones } }
            }
            .task {
                guard let origin = song.remix, let source = libraryVM.song(withID: origin.song) else {
                    songGone = true
                    return
                }
                let file = song.fileURL
                await covers.load(source, style: origin.recipe.style, showing: selection) { RemixCoverArt.levels(of: file) }
            }
        }
    }

    private func save() {
        guard let selection, !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            guard let data = await covers.final(selection)?.jpegData(compressionQuality: 0.9) else { return }
            ArtworkStore.replaceByHand(data, for: [song.id])
            libraryVM.objectWillChange.send()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            dismiss()
        }
    }
}
