import SwiftUI
import TipKit

// MARK: - Screen

/// Any song remade in another style: the app does it all, the rest is there
/// to change what it did.
struct RemixView: View {
    @State private var model: RemixModel
    let onClose: () -> Void
    @State private var picking: PickRequest?
    @State private var showsDrafts = false
    @State private var showsSave = false
    @State private var showsClip = false
    @State private var showsMixer = false
    @State private var tips = RemixTips.group()
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// Each opening its own: the Mac ignores a sheet asked again for the
    /// value it just closed.
    private struct PickRequest: Identifiable { let id = UUID() }

    /// Under a sheet that hides it all: nothing to animate.
    private var isCovered: Bool { sizeClass == .compact && (picking != nil || showsClip || showsSave) }

    init(songs: [Song], editing: Song? = nil, onClose: @escaping () -> Void) {
        _model = State(initialValue: RemixModel(songs: songs, editing: editing))
        self.onClose = onClose
    }

    var body: some View {
        GeometryReader { proxy in
            if proxy.size.width > proxy.size.height, proxy.size.height < 640 {
                // Side by side: the song on the left, the remix on the right.
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                    HStack(spacing: 24) {
                        VStack(spacing: 0) {
                            let cover = min(150, proxy.size.height - 270)
                            Spacer(minLength: 0)
                            if cover >= 70 {
                                RemixCover(model: model, side: cover, isCovered: isCovered, onPick: pick)
                                    .padding(.bottom, 10)
                            }
                            chip
                            MashupLyricLine(clock: model.clock)
                                .frame(height: 46)
                            transport
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: 420)
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            styles
                            RemixTimeline(model: model, isCovered: isCovered)
                                .popoverTip(tips.currentTip as? RemixTips.Sections, arrowEdge: .top)
                                .padding(.top, 14)
                            RemixTimes(model: model)
                                .padding(.horizontal, 6)
                                .padding(.top, 8)
                            sliders
                                .padding(.top, 10)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: 520)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 8)
                }
            } else {
                let cover = min(230, proxy.size.height - 596)
                VStack(spacing: 0) {
                    header
                        .padding(.horizontal, 20)
                        .padding(.top, 16)
                    Spacer(minLength: 8)
                    if cover >= 76 {
                        RemixCover(model: model, side: cover, isCovered: isCovered, onPick: pick)
                            .padding(.bottom, 16)
                    }
                    chip
                        .padding(.horizontal, 20)
                    MashupLyricLine(clock: model.clock)
                        .frame(height: 56)
                        .padding(.horizontal, 28)
                        .padding(.top, 10)
                    Spacer(minLength: 4)
                    styles
                    RemixTimeline(model: model, isCovered: isCovered)
                        .popoverTip(tips.currentTip as? RemixTips.Sections, arrowEdge: .top)
                        .padding(.horizontal, 16)
                        .padding(.top, 16)
                    RemixTimes(model: model)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)
                    transport
                        .padding(.top, 12)
                    sliders
                        .padding(.top, 16)
                        .padding(.horizontal, 28)
                    Spacer(minLength: 14)
                }
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
        }
        .background {
            RemixBackground(model: model)
                .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .tipImageStyle(.white)
        .sheet(item: $picking) { _ in
            MusicTilesPickerView(
                songs: model.songs,
                title: String(localized: "Remix"),
                showsDifficulty: false,
                recentKey: RemixModel.recentKey,
                matches: model.readySongs(),
                matchesTitle: String(localized: "Ready Right Away"),
                onCancel: { picking = nil }
            ) { song, _ in
                picking = nil
                model.choose(song)
            }
            .presentationBackground(Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255))
            .environment(\.colorScheme, .dark)
        }
        .sheet(isPresented: $showsSave) { RemixSaveSheet(model: model) }
        .sheet(isPresented: $showsClip) { ClipSheet(model: model, remix: model) { model.clipSource() } }
        .sheet(isPresented: $showsMixer) { RemixMixerSheet(model: model) }
        .sheet(isPresented: $showsDrafts) {
            RemixDraftsSheet(model: model) { draft in
                showsDrafts = false
                model.open(draft)
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.close() }
        .onChange(of: model.canPlay, initial: true) { _, ready in RemixTips.isReady = ready }
        .sensoryFeedback(.selection, trigger: model.styleTurn)
        .sensoryFeedback(.impact(weight: .light), trigger: model.diceTurn)
        .sensoryFeedback(.impact(weight: .light), trigger: model.editTurn)
        .sensoryFeedback(.success, trigger: model.readyTurn)
        .sensoryFeedback(.success, trigger: model.libraryTurn)
        .sensoryFeedback(trigger: model.draftID) { old, new in
            new != nil && old == nil ? .impact(weight: .medium) : .impact(weight: .light)
        }
    }

    private func pick() { picking = PickRequest() }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 0) {
            Button(action: onClose) { headerIcon("xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .padding(.trailing, 10)
            Button { showsDrafts = true } label: {
                headerIcon("rectangle.stack")
                    .symbolEffect(.bounce, value: model.draftTurn)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Drafts")
            .explained("Your remixes kept for later, with their settings.", in: Circle()) {
                Button("Show Drafts", systemImage: "rectangle.stack") { showsDrafts = true }
            }
            Spacer(minLength: 8)
            // The title, until there's something to go back on.
            ZStack {
                if model.canUndo || model.canRedo || model.canReset {
                    changes
                        .transition(.blurReplace)
                } else {
                    Text("Remix")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                        .transition(.blurReplace)
                }
            }
            .animation(.smooth(duration: 0.35), value: model.canUndo || model.canRedo || model.canReset)
            .layoutPriority(1)
            Spacer(minLength: 8)
            Button { model.toggleDraft() } label: {
                headerIcon(model.isDraft ? "bookmark.fill" : "bookmark")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .disabled(model.recipe == nil)
            .accessibilityLabel(model.isDraft ? Text("Remove from Drafts") : Text("Keep in Drafts"))
            .explained("Keeps this remix and its settings, to find it again in Drafts.", in: Circle()) {
                Button(model.isDraft ? LocalizedStringKey("Remove from Drafts") : LocalizedStringKey("Keep in Drafts"), systemImage: model.isDraft ? "bookmark.slash" : "bookmark") {
                    model.toggleDraft()
                }
                .disabled(model.recipe == nil)
            }
            .padding(.trailing, 10)
            Menu {
                Button("Add to Library…", systemImage: "plus") { showsSave = true }
                Divider()
                Button("Video Clip…", systemImage: "play.rectangle") { showsClip = true }
                Button("Full Audio", systemImage: "waveform") { model.export() }
            } label: {
                Group {
                    if model.exportProgress != nil {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 16, weight: .semibold))
                            .offset(y: -1)
                    }
                }
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(true), in: Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .tint(.white)
            .disabled(!model.canExport)
            .opacity(model.canExport || model.exportProgress != nil ? 1 : 0.4)
            .animation(.smooth(duration: 0.3), value: model.canExport)
            .accessibilityLabel("Share")
        }
    }

    private var changes: some View {
        HStack(spacing: 0) {
            change("arrow.uturn.backward", label: "Undo", isOn: model.canUndo, action: model.undo)
                .explained("Goes back to the remix before your last change.", in: Circle()) {
                    Button("Undo", systemImage: "arrow.uturn.backward", action: model.undo)
                        .disabled(!model.canUndo)
                }
            change("arrow.uturn.forward", label: "Redo", isOn: model.canRedo, action: model.redo)
                .explained("Puts back the change you just undid.", in: Circle()) {
                    Button("Redo", systemImage: "arrow.uturn.forward", action: model.redo)
                        .disabled(!model.canRedo)
                }
            change("arrow.counterclockwise", label: "Reset", isOn: model.canReset) { model.reset() }
                .explained("Puts everything back as the app first made it: style, sliders, tempo, key and sections. It can be undone.", in: Circle()) {
                    Button("Reset Everything", systemImage: "arrow.counterclockwise") { model.reset() }
                        .disabled(!model.canReset)
                    Button("Reset but Keep the Style", systemImage: "sparkles") { model.reset(keepingStyle: true) }
                        .disabled(!model.canReset)
                }
        }
        .glassEffect(.regular.interactive(true), in: Capsule())
    }

    private func change(_ symbol: String, label: LocalizedStringKey, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(isOn ? 0.9 : 0.3))
                .frame(minWidth: 28, maxWidth: 44)
                .frame(height: 44)
                .contentShape(Rectangle())
                .animation(.smooth(duration: 0.25), value: isOn)
        }
        .buttonStyle(.plain)
        .disabled(!isOn)
        .accessibilityLabel(label)
    }

    private func headerIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white.opacity(0.9))
            .frame(width: 44, height: 44)
            .glassEffect(.regular.interactive(true), in: Circle())
    }

    // MARK: Song

    private var chip: some View {
        Button(action: pick) {
            HStack(spacing: 8) {
                VStack(spacing: 1) {
                    Text(model.song?.title.titleDisplay ?? String(localized: "Choose a Song"))
                        .font(.headline)
                        .foregroundStyle(.white)
                    if let song = model.song {
                        Text(song.artist.artistDisplay)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                }
                .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 7)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .id(model.song?.id)
        .transition(.blurReplace)
        .animation(.smooth(duration: 0.35), value: model.song?.id)
        .accessibilityLabel("Song")
        .accessibilityValue(Text(model.song.map { "\($0.title), \($0.artist)" } ?? ""))
        .accessibilityHint("Changes the song")
        .explained("The song being remixed.", in: Capsule()) {
            Button("Choose Another Song", systemImage: "music.note.list", action: pick)
        }
    }

    // MARK: Styles

    private var styles: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(RemixStyle.allCases, id: \.self) { style in styleChip(style).id(style) }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .onChange(of: model.style, initial: true) { old, style in
                guard let style else { return }
                if old == style {
                    reader.scrollTo(style, anchor: .center)
                } else {
                    withAnimation(.smooth(duration: 0.4)) { reader.scrollTo(style, anchor: .center) }
                }
            }
            // The suggested one gets wider: the chosen one back in the middle.
            .onChange(of: model.suggested) {
                guard let style = model.style else { return }
                withAnimation(.smooth(duration: 0.4)) { reader.scrollTo(style, anchor: .center) }
            }
        }
        .frame(height: 42)
        .popoverTip(tips.currentTip as? RemixTips.Styles, arrowEdge: .bottom)
    }

    private func styleChip(_ style: RemixStyle) -> some View {
        let selected = model.style == style
        return Button { setStyle(style) } label: {
            HStack(spacing: 6) {
                if model.suggested == style {
                    Image(systemName: "sparkle")
                        .font(.caption.weight(.semibold))
                        .transition(.blurReplace)
                }
                Text(verbatim: style.name)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(selected ? .black : .white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 15)
            .frame(height: 42)
            .contentShape(Capsule())
            .glassEffect(selected ? .regular.tint(.white.opacity(0.92)).interactive() : .regular.interactive(), in: .capsule)
            .animation(.smooth(duration: 0.3), value: selected)
        }
        .buttonStyle(.plain)
        .disabled(model.song == nil || model.failed)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(model.suggested == style ? Text("Suggested for this song") : Text(verbatim: ""))
        .explained(style.detail, in: Capsule()) {
            Group {
                if style.keepsSong {
                    Button("Use This Style", systemImage: "sparkles") { setStyle(style) }
                } else {
                    Button("Remix in \(style.name)", systemImage: "sparkles") { setStyle(style) }
                }
            }
            .disabled(selected)
        }
    }

    private func setStyle(_ style: RemixStyle) {
        RemixTips.Styles().invalidate(reason: .actionPerformed)
        model.setStyle(style)
    }

    // MARK: Transport

    private var transport: some View {
        HStack(spacing: 18) {
            // Nothing to draw again in a song kept as it is.
            round("dice.fill", label: "Another Version", bounce: model.diceTurn, action: shuffle)
                .disabled(model.analysis == nil || model.keepsSong)
                .opacity(model.keepsSong ? 0.4 : 1)
                .animation(.smooth(duration: 0.3), value: model.keepsSong)
                .explained("The same style with other rhythms and another bass line.", in: Circle()) {
                    Button("Another Version", systemImage: "dice", action: shuffle)
                        .disabled(model.analysis == nil || model.keepsSong)
                }
                .popoverTip(tips.currentTip as? RemixTips.Version, arrowEdge: .bottom)
            round("backward.end.fill", label: "Previous Section") { model.skip(-1) }
                .disabled(model.shown == nil)
                .explained("Goes from one section of the remix to the other.", in: Circle()) { skips }
            Button { model.togglePlay() } label: {
                ZStack {
                    if model.wantsPlay {
                        // It starts by itself once it's ready.
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                            .transition(.blurReplace)
                    } else {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                            .contentTransition(.symbolEffect(.replace))
                            .transition(.blurReplace)
                    }
                }
                .frame(width: 72, height: 72)
                .glassEffect(.regular.interactive(true), in: Circle())
                .animation(.smooth(duration: 0.3), value: model.wantsPlay)
            }
            .buttonStyle(.plain)
            .disabled(model.song == nil || model.failed)
            .opacity(model.song == nil || model.failed ? 0.4 : 1)
            .accessibilityLabel(model.isPlaying ? Text("Pause") : Text("Play"))
            round("forward.end.fill", label: "Next Section") { model.skip(1) }
                .disabled(model.shown == nil)
                .explained("Goes from one section of the remix to the other.", in: Circle()) { skips }
            round("slider.horizontal.3", label: "Mixer") { showsMixer = true }
                .disabled(model.analysis == nil)
                .explained("The tempo, the key, and what plays: drums, bass, synths, chopped vocals, original music.", in: Circle()) {
                    Button("Open the Mixer", systemImage: "slider.horizontal.3") { showsMixer = true }
                        .disabled(model.analysis == nil)
                    Button("As the Style Has It", systemImage: "arrow.uturn.backward") { model.resetMix() }
                        .disabled(!model.isMixChanged)
                }
        }
    }

    @ViewBuilder private var skips: some View {
        Button("Previous Section", systemImage: "backward.end") { model.skip(-1) }
        Button("Next Section", systemImage: "forward.end") { model.skip(1) }
    }

    private func shuffle() {
        RemixTips.Version().invalidate(reason: .actionPerformed)
        model.shuffle()
    }

    private func round(_ symbol: String, label: LocalizedStringKey, bounce: Int = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .symbolEffect(.bounce, value: bounce)
                .frame(width: 46, height: 46)
                .glassEffect(.regular.interactive(true), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: Sliders

    private var sliders: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
            let voice = model.recipe.map { $0.voice ?? 0.5 }
            slider("Voice", low: "Voice Further Back", high: "Voice Further Forward", value: voice, set: model.setVoice)
                .explained("How far the voice stands out from the music.", in: Capsule()) {
                    Button("Voice Further Back", systemImage: "minus") { step(voice, by: -0.25, model.setVoice) }
                    Button("Voice Further Forward", systemImage: "plus") { step(voice, by: 0.25, model.setVoice) }
                }
            // The same rows for every style, what they do changing in place.
            let whole = model.keepsSong
            let energy = model.recipe?.energy
            slider(whole ? "Reverb" : "Energy", low: whole ? "Less Reverb" : "Calmer", high: whole ? "More Reverb" : "Wilder", value: energy, set: model.setEnergy)
                .explained(whole ? "How big the room around the song sounds." : "How hard it hits: softer drums and a gentle rise, or everything at full power.", in: Capsule()) {
                    Button(whole ? "Less Reverb" : "Calmer", systemImage: "minus") { step(energy, by: -0.25, model.setEnergy) }
                    Button(whole ? "More Reverb" : "Wilder", systemImage: "plus") { step(energy, by: 0.25, model.setEnergy) }
                }
            let last = whole ? model.speed : model.recipe?.original
            let setLast = whole ? model.setSpeed : model.setOriginal
            slider(whole ? "Speed" : "Original Song", low: whole ? "Slower" : "Less of the Original", high: whole ? "Faster" : "More of the Original", value: last, set: setLast)
                .explained(whole ? "How fast the song goes. Its pitch follows, like a record." : "How much of the song’s own music is left behind the new one.", in: Capsule()) {
                    Button(whole ? "Slower" : "Less of the Original", systemImage: "minus") { step(last, by: -0.25, setLast) }
                    Button(whole ? "Faster" : "More of the Original", systemImage: "plus") { step(last, by: 0.25, setLast) }
                }
        }
        .animation(.smooth(duration: 0.35), value: model.keepsSong)
        .disabled(model.analysis == nil)
        .opacity(model.analysis == nil ? 0.45 : 1)
        .animation(.smooth(duration: 0.3), value: model.analysis == nil)
    }

    private func slider(_ name: LocalizedStringKey, low: LocalizedStringKey, high: LocalizedStringKey, value: Double?, set: @escaping (Double) -> Void) -> some View {
        GridRow {
            Text(name)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .fixedSize()
                .contentTransition(.opacity)
            Slider(value: Binding(get: { value ?? 0.5 }, set: set), in: 0...1) { editing in
                if !editing { model.endSlider() }
            }
            .tint(.white.opacity(0.85))
            .accessibilityLabel(Text(name))
        }
    }

    private func step(_ value: Double?, by amount: Double, _ set: (Double) -> Void) {
        guard let value else { return }
        set(min(1, max(0, value + amount)))
        model.endSlider()
    }
}

// MARK: - Cover

/// The song's cover, beating with the kick. Until it's ready its colours
/// rise in it, as far as it's prepared.
private struct RemixCover: View {
    let model: RemixModel
    let side: CGFloat
    let isCovered: Bool
    let onPick: () -> Void

    var body: some View {
        TimelineView(.animation(paused: !model.isPlaying || isCovered)) { _ in
            let pulse = model.pulse()
            RemixCoverCard(song: model.song, side: side, prepared: prepared)
                .equatable()
                .scaleEffect(1 + 0.045 * pulse)
        }
        .frame(width: side, height: side)
        .id(model.song?.id)
        .transition(.opacity.combined(with: .scale(scale: 0.85)))
        .animation(.spring(duration: 0.5, bounce: 0.15), value: model.song?.id)
        .onTapGesture(perform: onPick)
        .accessibilityHidden(true)
    }

    private var prepared: Double {
        if model.failed { return 0 }
        if let separation = model.separation { return separation * 0.95 }
        return model.analysis == nil ? 0.95 : 1
    }
}

private struct RemixCoverCard: View, Equatable {
    let song: Song?
    let side: CGFloat
    let prepared: Double

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.song?.id == b.song?.id && a.side == b.side && a.prepared == b.prepared
    }

    var body: some View {
        ZStack {
            if prepared < 1 {
                cover
                    .grayscale(1)
                    .opacity(0.55)
            }
            cover
                .mask(alignment: .bottom) {
                    Rectangle()
                        .frame(height: side * prepared)
                }
        }
        .background(.black, in: .rect(cornerRadius: side * 0.06, style: .continuous))
        .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
        .animation(.smooth(duration: 0.6), value: prepared)
    }

    private var cover: some View {
        ArtworkImage(source: song?.artworkSource, cornerRadius: side * 0.06, points: side)
            .frame(width: side, height: side)
    }
}

/// The cover's colour, brighter as the remix gets louder.
private struct RemixBackground: View {
    let model: RemixModel

    private var intensity: Double {
        guard let shown = model.shown, let section = model.section, shown.blocks.indices.contains(section) else { return 0.35 }
        return shown.blocks[section].role.intensity
    }

    var body: some View {
        ZStack {
            Color.black
            LinearGradient(colors: [model.backdrop, model.backdrop.opacity(0.45)], startPoint: .top, endPoint: .bottom)
                .opacity(0.95)
            RadialGradient(colors: [model.color.opacity(0.42), .clear], center: UnitPoint(x: 0.5, y: 0.24), startRadius: 0, endRadius: 420)
                .opacity(model.isPlaying ? intensity : 0.2)
        }
        .animation(.smooth(duration: 0.8), value: model.song?.id)
        .animation(.smooth(duration: 0.7), value: intensity)
        .animation(.smooth(duration: 0.7), value: model.isPlaying)
    }
}

/// Where it is, what it's doing, what's left.
private struct RemixTimes: View {
    let model: RemixModel

    var body: some View {
        HStack {
            Text(MashupProgress.clock(model.clock.time))
            Spacer()
            Text(model.status ?? "")
                .lineLimit(1)
                .contentTransition(.numericText())
            Spacer()
            Text("-" + MashupProgress.clock(model.duration - model.clock.time))
        }
        .font(.caption.weight(.medium))
        .monospacedDigit()
        .foregroundStyle(.white.opacity(0.55))
        .animation(.smooth, value: model.status)
    }
}

// MARK: - Sections

/// The whole remix, section by section: touch or drag to go there, hold a
/// section to change it.
private struct RemixTimeline: View {
    let model: RemixModel
    let isCovered: Bool
    @State private var scrub: TimeInterval?
    @State private var crossed = 0

    static let height: CGFloat = 78
    static let gap: CGFloat = 3

    /// Where each section is, in points and in seconds.
    struct Slot: Equatable {
        var x: CGFloat
        var width: CGFloat
        var start: TimeInterval
        var length: TimeInterval
    }

    static func slots(_ recipe: RemixRecipe, width: CGFloat) -> [Slot] {
        // The short ones a little wider than they last: room to hold them.
        func weight(_ block: RemixBlock) -> CGFloat { pow(CGFloat(max(block.bars, 1)), 0.7) }
        let total = max(recipe.blocks.map(weight).reduce(0, +), 1)
        let usable = max(0, width - gap * CGFloat(recipe.blocks.count - 1))
        var x: CGFloat = 0, bar = 0
        return recipe.blocks.map { block in
            let slot = Slot(x: x, width: usable * weight(block) / total,
                            start: Double(bar) * recipe.barLength, length: Double(block.bars) * recipe.barLength)
            x += slot.width + gap
            bar += block.bars
            return slot
        }
    }

    static func x(of time: TimeInterval, in slots: [Slot]) -> CGFloat {
        guard let slot = slots.last(where: { $0.start <= time + 0.0001 }) ?? slots.first else { return 0 }
        return slot.x + slot.width * CGFloat(min(1, max(0, (time - slot.start) / max(slot.length, 0.001))))
    }

    static func time(at x: CGFloat, in slots: [Slot]) -> TimeInterval {
        guard let slot = slots.last(where: { $0.x <= x }) ?? slots.first else { return 0 }
        return slot.start + slot.length * Double(min(1, max(0, (x - slot.x) / max(slot.width, 0.001))))
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            if let recipe = model.shown, width > 0 {
                let slots = Self.slots(recipe, width: width)
                ZStack(alignment: .topLeading) {
                    ForEach(Array(recipe.blocks.enumerated()), id: \.element.id) { i, block in
                        section(block, index: i, slot: slots[i], of: recipe)
                            .offset(x: slots[i].x)
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                    playhead(slots)
                }
                .frame(width: width, height: Self.height, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { model.seek(to: Self.time(at: $0.location.x, in: slots)) })
                .gesture(drag(slots))
                .transition(.opacity)
            } else {
                // Its place while the song is prepared.
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.white.opacity(0.07))
                    .transition(.opacity)
            }
        }
        .frame(height: Self.height)
        .animation(.smooth(duration: 0.4), value: model.shown == nil)
        .sensoryFeedback(.selection, trigger: crossed)
    }

    private func drag(_ slots: [Slot]) -> some Gesture {
        DragGesture(minimumDistance: 5)
            .onChanged { value in
                let time = Self.time(at: value.location.x, in: slots)
                let before = scrub.flatMap { t in slots.lastIndex { $0.start <= t } }
                if before != nil, before != slots.lastIndex(where: { $0.start <= time }) { crossed += 1 }
                scrub = time
            }
            .onEnded { _ in
                if let scrub { model.seek(to: scrub) }
                scrub = nil
            }
    }

    private func playhead(_ slots: [Slot]) -> some View {
        let paused = !model.isPlaying || model.isWaiting || isCovered
        // Paused, it's drawn again when the time changes (a seek).
        let _ = paused ? model.clock.time : 0
        return TimelineView(.animation(paused: paused)) { _ in
            Capsule()
                .fill(.white)
                .frame(width: 2.5, height: Self.height + 10)
                .shadow(color: .black.opacity(0.35), radius: 3)
                .offset(x: Self.x(of: scrub ?? model.displayTime, in: slots) - 1.25, y: -5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func section(_ block: RemixBlock, index: Int, slot: Slot, of recipe: RemixRecipe) -> some View {
        let playing = model.section == index
        let shape = RoundedRectangle(cornerRadius: min(12, slot.width / 2.5), style: .continuous)
        return RemixSection(block: block, style: recipe.style, levels: levels(slot), color: model.color, isPlaying: playing)
            .equatable()
            .frame(width: slot.width, height: Self.height)
            .contentShape(shape)
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: block.name(in: recipe.style)))
            .accessibilityValue(Text("\(block.bars) bars"))
            .accessibilityAddTraits(playing ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { model.seek(to: slot.start) }
            .contentShape(.contextMenuPreview, shape)
            .contextMenu { menu(block, recipe: recipe) }
            .tint(.white)
    }

    @ViewBuilder private func menu(_ block: RemixBlock, recipe: RemixRecipe) -> some View {
        Section {
            if !recipe.style.keepsSong {
                Menu("Turn Into", systemImage: "arrow.triangle.2.circlepath") {
                    ForEach(RemixBlock.Role.choices, id: \.self) { role in
                        let isCurrent = block.role == role || role == .drop && block.role == .hook
                        Button {
                            changed()
                            model.setRole(role, of: block.id)
                        } label: {
                            Label { Text(verbatim: role.name) } icon: { Image(systemName: isCurrent ? "checkmark" : role.symbol) }
                        }
                        .disabled(isCurrent)
                    }
                }
            }
            Toggle(isOn: Binding(get: { block.sings }, set: { _ in
                changed()
                model.toggleVoice(of: block.id)
            })) {
                Label("Vocals", systemImage: "music.mic")
            }
        } header: {
            Text("\(block.name(in: recipe.style)) · \(block.bars) bars")
        }
        Section {
            Button("Longer", systemImage: "arrow.left.and.right") { changed(); model.resize(block.id, by: 4) }
                .disabled(block.bars >= 64 || !model.isLongEnough)
            Button("Shorter", systemImage: "arrow.right.and.line.vertical.and.arrow.left") { changed(); model.resize(block.id, by: -4) }
                .disabled(block.bars <= 4)
            Button("Duplicate", systemImage: "plus.square.on.square") { changed(); model.duplicate(block.id) }
                .disabled(!model.isLongEnough)
        }
        Section {
            if recipe.isArranged {
                Button("All Sections as Before", systemImage: "arrow.uturn.backward") { model.resetSections() }
            }
            Button("Remove", destructiveImage: "trash") { changed(); model.remove(block.id) }
                .disabled(recipe.blocks.count < 2)
        }
    }

    private func changed() { RemixTips.Sections().invalidate(reason: .actionPerformed) }

    /// How loud the section is, one value for each wave drawn.
    private func levels(_ slot: Slot) -> [Float?] {
        let values = model.overview
        let count = max(1, Int((slot.width - 3) / RemixSection.pitch))
        guard !values.isEmpty else { return Array(repeating: nil, count: count) }
        return (0..<count).map { i in
            let from = (slot.start + slot.length * Double(i) / Double(count)) * RemixModel.barsPerSecond
            let to = (slot.start + slot.length * Double(i + 1) / Double(count)) * RemixModel.barsPerSecond
            let first = min(values.count - 1, Int(from)), last = min(values.count - 1, max(first, Int(to.rounded(.up)) - 1))
            var level: Float?
            for value in values[first...last] { if let value { level = max(level ?? 0, value) } }
            return level
        }
    }
}

/// One section: its waves over its colour, brighter where it's louder.
private struct RemixSection: View, Equatable {
    let block: RemixBlock
    let style: RemixStyle
    let levels: [Float?]
    let color: Color
    let isPlaying: Bool

    static let pitch: CGFloat = 4

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.block == b.block && a.style == b.style && a.levels == b.levels && a.color == b.color && a.isPlaying == b.isPlaying
    }

    var body: some View {
        let intensity = block.role.intensity
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: min(12, size.width / 2.5), style: .continuous)
                    .fill(color.opacity((isPlaying ? 0.20 : 0.08) + 0.20 * intensity))
                Canvas { context, size in draw(in: size, context: &context) }
                HStack(spacing: 4) {
                    Image(systemName: block.symbol(in: style))
                    if size.width > 74 {
                        Text(verbatim: block.name(in: style))
                            .lineLimit(1)
                    }
                    if !block.sings, size.width > 96 {
                        Image(systemName: "music.mic")
                            .symbolVariant(.slash)
                            .opacity(0.6)
                    }
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(isPlaying ? 0.95 : 0.65))
                .padding(.top, 7)
                .padding(.leading, size.width > 30 ? 8 : 0)
                .frame(width: size.width, alignment: size.width > 30 ? .leading : .center)
                .opacity(size.width > 17 ? 1 : 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: min(12, size.width / 2.5), style: .continuous))
        }
        .animation(.smooth(duration: 0.35), value: isPlaying)
    }

    private func draw(in size: CGSize, context: inout GraphicsContext) {
        let top: CGFloat = 24, room = size.height - top - 7
        let count = levels.count
        let start = (size.width - CGFloat(count) * Self.pitch) / 2 + (Self.pitch - 2.4) / 2
        var ready = Path(), waiting = Path()
        for (i, level) in levels.enumerated() {
            let height = max(2.4, CGFloat(level.map { pow($0, 2.2) } ?? 0.06) * room)
            let bar = Path(roundedRect: CGRect(x: start + CGFloat(i) * Self.pitch, y: top + (room - height) / 2, width: 2.4, height: height), cornerRadius: 1.2)
            if level == nil { waiting.addPath(bar) } else { ready.addPath(bar) }
        }
        context.fill(waiting, with: .color(.white.opacity(0.2)))
        context.fill(ready, with: .color(color.opacity(isPlaying ? 1 : 0.62)))
    }
}

// MARK: - Mixer

/// The tempo, the key and what plays.
private struct RemixMixerSheet: View {
    let model: RemixModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    stepper("Tempo", symbol: "metronome", value: "\(Int((model.recipe?.bpm ?? 120).rounded())) BPM", number: model.recipe?.bpm ?? 0,
                            canLower: (model.recipe?.bpm ?? 0) > model.tempos.lowerBound + 0.01, canRaise: (model.recipe?.bpm ?? 0) < model.tempos.upperBound - 0.01) {
                        model.setTempo((model.recipe?.bpm ?? 120) + Double($0 * 2))
                    }
                    let key = model.recipe?.semitones ?? 0
                    stepper("Key", symbol: "tuningfork", value: key == 0 ? "0" : key > 0 ? "+\(key)" : "−\(-key)", number: Double(key),
                            canLower: key > -6, canRaise: key < 6) { model.setSemitones(key + $0) }
                }
                Section {
                    ForEach(RemixLayer.allCases.filter { !model.keepsSong || $0 == .original }, id: \.self) { layer in
                        Toggle(isOn: Binding(get: { model.recipe?.muted.contains(layer) == false }, set: { _ in model.toggle(layer) })) {
                            Label {
                                Text(layer.name)
                            } icon: {
                                Image(systemName: layer.symbol)
                                    .foregroundStyle(.white)
                            }
                        }
                        .tint(.green)
                    }
                }
                Section {
                    Button("As the Style Has It", systemImage: "arrow.uturn.backward") { model.resetMix() }
                        .disabled(!model.isMixChanged)
                }
            }
            .navigationTitle("Mixer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .tint(.white)
        .environment(\.colorScheme, .dark)
        .presentationDetents([.medium, .large])
        .sensoryFeedback(.selection, trigger: model.recipe?.bpm)
        .sensoryFeedback(.selection, trigger: model.recipe?.semitones)
    }

    private func stepper(_ name: LocalizedStringKey, symbol: String, value: String, number: Double, canLower: Bool, canRaise: Bool, change: @escaping (Int) -> Void) -> some View {
        HStack {
            Label {
                Text(name)
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(.white)
            }
            Spacer()
            Text(verbatim: value)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(.numericText(value: number))
                .animation(.smooth(duration: 0.25), value: number)
            Stepper {
                Text(name)
            } onIncrement: {
                if canRaise { change(1) }
            } onDecrement: {
                if canLower { change(-1) }
            }
            .labelsHidden()
            .accessibilityValue(Text(verbatim: value))
        }
    }
}

// MARK: - Drafts

/// The remixes kept for later.
private struct RemixDraftsSheet: View {
    let model: RemixModel
    let onOpen: (RemixDraft) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.drafts) { draft in
                    row(draft)
                        .swipeActions {
                            Button(role: .destructive) { model.deleteDraft(draft.id) } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(.red)
                        }
                        .contextMenu {
                            Button("Delete", destructiveImage: "trash") { model.deleteDraft(draft.id) }
                        }
                }
            }
            .overlay {
                if model.drafts.isEmpty {
                    ContentUnavailableView {
                        Label("No Drafts", systemImage: "bookmark")
                    } description: {
                        Text("Tap \(Image(systemName: "bookmark")) to keep a remix and come back to it later.")
                    }
                }
            }
            .animation(.smooth(duration: 0.3), value: model.drafts.map(\.id))
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .tint(.white)
        .environment(\.colorScheme, .dark)
        .presentationDetents([.medium, .large])
    }

    private func row(_ draft: RemixDraft) -> some View {
        let available = model.canOpen(draft)
        let isOpen = model.draftID == draft.id
        return Button { isOpen ? dismiss() : onOpen(draft) } label: {
            HStack(spacing: 12) {
                ArtworkImage(source: model.song(draft.song)?.artworkSource, cornerRadius: 6, points: 48)
                    .frame(width: 48, height: 48)
                    .background(Color(white: 0.16), in: .rect(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(draft.title.titleDisplay)
                    Text(verbatim: "\(draft.recipe.style.name) · \(draft.artist.artistDisplay)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                if !available {
                    Text("Unavailable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if isOpen {
                    Image(systemName: "waveform")
                        .font(.subheadline.weight(.semibold))
                        .symbolEffect(.variableColor.iterative, isActive: model.isPlaying)
                        .accessibilityHidden(true)
                } else {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(draft.changed, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // Already separated: it opens without waiting.
                        if VocalsCache.contains(draft.song) {
                            Label("Ready", systemImage: "bolt.fill")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .foregroundStyle(.primary)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .opacity(available ? 1 : 0.45)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }
}
