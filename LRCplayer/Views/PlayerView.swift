import SwiftUI
import MediaPlayer
import AVKit
import UIKit
import Combine
import TipKit

/// Fullscreen Now Playing. Presented as a full-screen cover that zooms out of
/// the mini player (and back into it on swipe down), like Apple Music.
struct PlayerView: View {
    @ObservedObject var playerVM: PlayerViewModel
    @ObservedObject var libraryVM: LibraryViewModel
    /// False when the presenting card draws the backdrop itself.
    var drawsBackground = true
    /// Handed on to the iPad layout's parts, hosted on their own.
    @Environment(\.appServicesStorage) private var servicesStorage
    /// Only its actions are used (going to the artist, the album, the
    /// lyrics importer): observed, every push, pop or tab switch re-ran the
    /// whole player, closed or not.
    @Environment(\.appServices) private var services
    private var router: AppRouter { services.router }
    @Namespace private var controlsSpace
    @AppStorage(MusicVideoCompactControls.key) private var compactControls = MusicVideoCompactControls.fallback.rawValue
    @State private var scrubbingTime: TimeInterval?
    @State private var playlistPickerSong: Song?
    @State private var lyricsSurfaceReady = false
    /// The seek bar's height: the controls' other rows are fixed (see
    /// `controlsHeight`).
    @State private var seekHeight: CGFloat = 0
    /// Read by the lyrics' header row, which is hosted on its own: it
    /// follows without the lyrics page being rebuilt.
    @StateObject private var foldState = ControlsFoldState()
    /// The iPad layout's parts, measured: title row, and the rest.
    @State private var tallInfoHeight: CGFloat = 56
    @State private var tallPlaybackHeight: CGFloat = 270
    /// Turning from one side to the other keeps the same size: this redraws.
    @State private var topOnTheRight = PlayerView.isTopOnTheRight
    /// The iPad's wide layout: the cover stays in sight beside the lyrics.
    @State private var isWideLayout = false
    @State private var isShortLandscapeLayout = false
    /// The short landscape player's slider, folded away beside Up Next.
    @State private var seekFolded = false
    @AppStorage(NowPlayingArtworkStyle.storageKey) private var fullScreenArtworkSetting = false
    @AppStorage("hiddenSettingsUnlocked") private var hiddenSettingsUnlocked = false
    /// A hidden feature: off for anyone without hidden settings showing.
    private var fullScreenArtwork: Bool { fullScreenArtworkSetting && hiddenSettingsUnlocked }
    @AppStorage(MotionArtworkService.storageKey) private var motionArtwork = true
    @ObservedObject private var motion = MotionArtworkState.shared
    @ObservedObject private var musicVideo = MusicVideoPlayer.shared
    @ObservedObject private var coverPrompt = MissingCoverPrompt.shared
    @State private var videoPickerSong: Song?
    /// "Ask About This Song": a conversation over the blurred player.
    @State private var asksAboutSong = false
    /// The lyrics are already in the usual language: which one instead?
    @State private var picksTranslation = false
    /// Sideways beside the lyrics, the song swiped to from a video: its
    /// cover stays the square it came in as (as tall as the video) until
    /// its own video takes its place, or it settles to a cover's size.
    @State private var sidewaysLanding: SidewaysLanding?
    @State private var sidewaysSettle: Task<Void, Never>?
    private let transitionAnchors = PlayerModeTransitionAnchors.nowPlaying
    /// Where the short landscape player's cover flies from and to.
    @StateObject private var flightAnchors = PlayerModeTransitionAnchors()

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if drawsBackground {
                    PlayerBackgroundRepresentable(artwork: playerVM.currentSong?.artworkSource)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Turning, the old layout leaves at once: a still of it
                // fades out over the new one, so it isn't drawn (and
                // faded) a second time underneath.
                if Self.isShortLandscape(geometry.size) {
                    shortLandscapeLayout(in: geometry)
                        .transition(.identity)
                } else if Self.isSideBySide(geometry.size) || Self.isTallRegular(geometry.size) {
                    // One layout either way up: turning keeps every part.
                    iPadLayout(in: geometry)
                        .transition(.identity)
                } else {
                    stackedLayout(in: geometry)
                        .transition(.identity)
                }
            }
        }
        .ignoresSafeArea()
        .overlay {
            InFrontOfVideo(isActive: playerVM.showPlayer && ((playerVM.playbackError ?? musicVideo.message) != nil || coverPrompt.offer != nil)) {
            VStack(spacing: 8) {
                StatusToast(message: playerVM.playbackError ?? musicVideo.message, showsProgress: playerVM.playbackError == nil && (musicVideo.isSearching || musicVideo.isLoadingVideo),
                            tint: playerVM.currentSong?.coverMenuTint,
                            actionTitle: playerVM.playbackError == nil && musicVideo.messageLink != nil ? String(localized: "Open in YouTube") : nil,
                            onAction: { musicVideo.openMessageLink() },
                            onDismiss: playerVM.playbackError == nil && musicVideo.message != nil ? { musicVideo.dismissMessage() } : nil)
                MissingCoverBanner(prompt: coverPrompt, isHidden: !playerVM.showPlayer)
            }
            .padding(.top, 44)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
        .overlay {
            if asksAboutSong, playerVM.showPlayer, let song = playerVM.currentSong {
                SongChatOverlay(song: song, currentTime: { playerVM.currentTime }) {
                    asksAboutSong = false
                }
            }
        }
        .onChange(of: playerVM.showPlayer) { _, shown in
            if !shown { asksAboutSong = false }
        }
        .onChange(of: asksAboutSong) { _, asks in
            MusicVideoPlayer.shared.isCovered = asks
        }
        .onGeometryChange(for: CGSize.self, of: \.size) { size in
            topOnTheRight = Self.isTopOnTheRight
            isWideLayout = !Self.isShortLandscape(size) && (Self.isSideBySide(size) || Self.isTallRegular(size))
            isShortLandscapeLayout = Self.isShortLandscape(size)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // The interface turns a moment after the device does (and may
            // not turn at all: locked, or face up).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                topOnTheRight = Self.isTopOnTheRight
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Self.interfaceWillTurn)) { _ in
            topOnTheRight = Self.isTopOnTheRight
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden(false)
        .sheet(item: $playlistPickerSong) { song in
            PlayerPlaylistPickerSheet(song: song)
        }
        .sheet(item: $videoPickerSong) { song in
            MusicVideoPickerSheet(song: song)
        }
        .sheet(isPresented: $picksTranslation) {
            TranslationLanguageSheet { language in
                LyricsTranslator.shared.setTranslated(true, to: language)
                showLyricsIfHidden()
            }
        }
        .sheet(item: Binding(
            get: { playerVM.showPlayer ? coverPrompt.picker : nil },
            set: { coverPrompt.picker = $0 }
        )) { album in
            AlbumCoverPicker(album: album)
                .environmentObject(libraryVM)
        }
        // A mashup's cover touched: the clip of its voice's song, or its music's.
        .confirmationDialog("Which Music Video?", isPresented: Binding(
            get: { musicVideo.asksMashupClip != nil },
            set: { if !$0 { musicVideo.asksMashupClip = nil } }
        ), titleVisibility: .visible, presenting: musicVideo.asksMashupClip) { song in
            if let origin = song.mashup {
                if let vocals = MashupLibrary.song(of: origin, side: .vocals) {
                    Button("Vocals: \(vocals.title)") { musicVideo.showMashupClip(.vocals, for: song) }
                }
                if let music = MashupLibrary.song(of: origin, side: .music) {
                    Button("Music: \(music.title)") { musicVideo.showMashupClip(.music, for: song) }
                }
            }
        }
        .onChange(of: musicVideo.picksAnotherVideo) { _, picks in
            guard picks else { return }
            musicVideo.picksAnotherVideo = false
            videoPickerSong = playerVM.currentSong
        }
        .onChange(of: playerVM.currentSong?.id, initial: true) {
            musicVideo.setSong(playerVM.currentSong)
            motion.setSong(playerVM.currentSong)
            updateStill()
        }
        .onChange(of: fullScreenArtwork) { updateStill() }
        .onChange(of: motion.video) { updateStill() }
        .onChange(of: motionArtwork) {
            motion.refresh(for: playerVM.currentSong)
        }
        .onChange(of: playerVM.isPlaying, initial: true) { _, playing in
            motion.isPlaying = playing
        }
        .onChange(of: isWideLayout) { updateVideoPlace() }
        .onChange(of: isShortLandscapeLayout) { updateVideoPlace() }
        .onChange(of: playerVM.showsPanel, initial: true) { _, shows in
            MusicVideoTip.coverIsShown = !shows
            updateVideoPlace()
            motion.isDimmed = shows
            updateStill()
        }
        .task {
            // The lyrics surface is built once the first opening has settled.
            // (The cover pager is built up front: the player is prepared before
            // it is first shown, and swapping it in later made the cover blink.)
            try? await Task.sleep(for: .milliseconds(600))
            lyricsSurfaceReady = true
        }
    }

    /// A wide, short screen (an unfolded iPhone Duo or an iPad held
    /// sideways): the cover and controls make a column, lyrics go beside it.
    static func isSideBySide(_ size: CGSize) -> Bool {
        size.width >= 700 && size.width > size.height * 1.15
    }

    /// An iPad upright, or a large, squarish window: room for a large
    /// cover over the controls, and for a header over the lyrics.
    static func isTallRegular(_ size: CGSize) -> Bool {
        size.width >= 680 && size.height >= 680 && !isSideBySide(size)
    }

    /// An iPhone turned sideways: too short for a column under the cover.
    static func isShortLandscape(_ size: CGSize) -> Bool {
        size.width > size.height * 1.15 && size.height < 500
    }

    /// The cover (or the music video) on the phone's top half, the title
    /// and controls on the other. With the lyrics, the cover stays where it
    /// is with the title under it, and the lyrics take the other half over
    /// the same controls, folded into one row.
    private func shortLandscapeLayout(in geometry: GeometryProxy) -> some View {
        let insets = Self.deviceInsets
        let top = topSafePadding(from: geometry) + 20
        let bottom = max(16, insets.bottom + 4)
        let controlsWidth = min(max(geometry.size.width * 0.42, 320), 420)
        // The lyrics or Up Next.
        let showsLyrics = playerVM.showsPanel
        // The cover stays on the phone's top half whichever way it turns:
        // with the top to the right, the sides swap.
        let mirrored = topOnTheRight
        let hasVideo = playerVM.currentSong.map { musicVideo.shownSongID == $0.id } ?? false
        let cover = landscapeCoverMetrics(in: geometry, top: top, bottom: bottom, controlsWidth: controlsWidth, video: hasVideo)
        // Swiped to from a video, its own not there yet: still the square
        // it came in as, where the video was.
        let landed = showsLyrics && !hasVideo ? sidewaysLanding.flatMap { $0.to == playerVM.currentSong?.id ? $0 : nil } : nil
        let shown = landed.map { CGSize(width: $0.side, height: $0.side) } ?? (showsLyrics ? cover.withLyrics : cover.alone)
        // Drawn once at its largest, then only scaled: the cover shrinks
        // for the lyrics with the same spring as for a pause.
        let fit = shown.width / max(1, cover.rendered.width)
        let anchor = CGSize(width: shown.width * artworkScale, height: shown.height * artworkScale)
        // The cover's half, from the screen's edge to the lyrics' (a little
        // past it, where it has faded out). Its pages are cut to it: they
        // come in from the screen's edge, or out from under the lyrics,
        // never over them; the video keeps to it too.
        let outer = mirrored ? insets.right : insets.left
        let half = geometry.size.width - controlsWidth - (mirrored ? insets.left : insets.right)
        let reach: CGFloat = 8
        let place = Self.landscapePlace(width: landed?.placeWidth ?? shown.width, half: half, outer: outer)
        let clip = MusicVideoClip(
            width: half + reach,
            shift: ((half + reach) / 2 - place) * (mirrored ? -1 : 1),
            fade: 24,
            fadesMaxX: !mirrored
        )
        // Beside a video, the next and previous songs' covers are drawn as
        // they'll be once theirs: a cover's size and place, not the video's.
        // Beside the lyrics too, they come in as tall as the video, where
        // it is (as in portrait): the one swiped to stays so a moment.
        let plain = hasVideo ? landscapeCoverMetrics(in: geometry, top: top, bottom: bottom, controlsWidth: controlsWidth, video: false) : cover
        let plainShown = showsLyrics ? plain.withLyrics : plain.alone
        let plainPlace = Self.landscapePlace(width: plainShown.width, half: half, outer: outer)
        // The songs around hand over in the video's own frame.
        let carries = hasVideo && MusicVideoFeature.carriesOn
        let videoBeside = hasVideo && showsLyrics
        let landing = videoBeside && !carries ? SidewaysLanding(to: nil, side: shown.height, placeWidth: shown.width) : nil

        return ZStack(alignment: .top) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    // The cover's place. The pages lie over it just far
                    // enough apart that at rest the neighbours (and their
                    // shadows) wait off the screen, or behind the lyrics.
                    Color.clear
                        .frame(width: shown.width, height: shown.height + 40)
                        .overlay {
                            FullscreenCoverPager(
                                previousSong: playerVM.previousSongPreview,
                                currentSong: playerVM.currentSong,
                                nextSong: playerVM.nextSongPreview,
                                artworkSize: cover.side,
                                artworkScale: artworkScale * fit,
                                allowsPaging: true,
                                resetID: 0,
                                neighbourArtworkSize: carries ? cover.side : (videoBeside ? shown.height : plainShown.width) / fit,
                                neighbourShift: videoBeside || carries ? 0 : (place - plainPlace) * (mirrored ? 1 : -1),
                                videoClip: clip,
                                transitionAnchors: transitionAnchors,
                                onPrevious: {
                                    land(landing, on: playerVM.previousSongPreview)
                                    playerVM.previousTrack()
                                },
                                onNext: {
                                    land(landing, on: playerVM.nextSongPreview)
                                    playerVM.next()
                                }
                            )
                            .frame(width: (half + outer + cover.rendered.width) / 2 + Self.landscapeShadowRoom, height: cover.rendered.height + 40)
                            .mask {
                                LinearGradient(
                                    stops: [.init(color: .black, location: 0), .init(color: .black, location: 1 - clip.fade / clip.width), .init(color: .clear, location: 1)],
                                    startPoint: mirrored ? .trailing : .leading,
                                    endPoint: mirrored ? .leading : .trailing
                                )
                                .frame(width: clip.width)
                                .padding(.vertical, -80)
                                .offset(x: clip.shift)
                            }
                        }
                        .overlay {
                            NativePlayerTransitionAnchor(role: .large, anchors: transitionAnchors)
                                .frame(width: anchor.width, height: anchor.height)
                                .allowsHitTesting(false)
                        }

                    if showsLyrics {
                        landscapeInfoRow
                            // As wide as the cover playing: it keeps its
                            // width when a pause shrinks the cover.
                            .frame(width: shown.width)
                            .padding(.top, 2)
                            .transition(.opacity.combined(with: .offset(y: 12)))
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Centered on `place`, between this and the controls.
                .padding(mirrored ? .trailing : .leading, 2 * place - half)
                .environment(\.layoutDirection, .leftToRight)

                // One set of controls either way: opening the lyrics, they
                // slide down to the bottom and fold into one row, and the
                // lyrics take the room they leave.
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                        .frame(maxHeight: showsLyrics ? 0 : .infinity)
                    ZStack(alignment: .top) {
                        if showsLyrics {
                            // The lines keep their 28-point margins in
                            // portrait; here they spread to the slider's
                            // ends, or looked squeezed above it. Up Next's
                            // rows line up with the slider too.
                            PlayerPanelContent(playerVM: playerVM, lyricsReady: true, queueInset: 6, queueTop: 16, lyricsSpread: Self.landscapeLyricsSpread)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .clipped()
                                .transition(.opacity)
                        } else {
                            VStack(spacing: 0) {
                                songInfoRow(showsArtwork: false)
                                    .padding(.bottom, 10)
                                NowPlayingLyricPreview(playerVM: playerVM)
                            }
                            .padding(.horizontal, 24)
                            .transition(.opacity.combined(with: .offset(y: -10)))
                        }
                    }
                    // Beside Up Next, the slider makes way for one more
                    // song: the list is short enough here.
                    playbackSection(compact: showsLyrics, hidesSeek: seekFolded)
                        .padding(.horizontal, showsLyrics ? 4 : 24)
                    Spacer(minLength: 0)
                        .frame(maxHeight: showsLyrics ? 0 : .infinity)
                }
                .frame(width: controlsWidth)
                .padding(mirrored ? .leading : .trailing, mirrored ? insets.left : insets.right)
                .environment(\.layoutDirection, .leftToRight)
            }
            .environment(\.layoutDirection, mirrored ? .rightToLeft : .leftToRight)
            .padding(.top, top)
            .padding(.bottom, bottom)

            grabber
                .padding(.top, topSafePadding(from: geometry))
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        .animation(.spring(duration: 0.5, bounce: 0.1), value: showsLyrics)
        .onAppear { seekFolded = playerVM.showsQueue }
        .onChange(of: playerVM.showsQueue) { _, shows in
            // Its own transaction: only the slider and the room it leaves
            // move, with the panel's spring.
            withAnimation(.spring(duration: 0.5, bounce: 0.1)) { seekFolded = shows }
        }
    }

    /// How far the cover's shadow reaches sideways (see `PathShadow`): the
    /// pages lie this much further apart than the cover's far edge from
    /// the screen's.
    private static let landscapeShadowRoom: CGFloat = 40

    /// How far the landscape lyrics reach past their column on each side:
    /// their text then starts and ends where the slider does.
    private static let landscapeLyricsSpread: CGFloat = 23

    private struct SidewaysLanding: Equatable {
        /// The song swiped to.
        let to: UUID?
        let side: CGFloat
        /// The width its place is found for: the video's, so it lands
        /// where the video was.
        let placeWidth: CGFloat
    }

    /// A swipe beside a video and the lyrics is landing on `song`: its cover
    /// stays the square it came in as until its own video comes (as in
    /// portrait), or folds to a cover's size and place.
    private func land(_ landing: SidewaysLanding?, on song: Song?) {
        sidewaysSettle?.cancel()
        guard let landing, let id = song?.id else {
            sidewaysLanding = nil
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            sidewaysLanding = SidewaysLanding(to: id, side: landing.side, placeWidth: landing.placeWidth)
        }
        sidewaysSettle = Task { @MainActor in
            // A beat for the player to ask for the new song's video.
            try? await Task.sleep(for: .milliseconds(150))
            var waited = 0.15
            while !Task.isCancelled, waited < 3,
                  let wanted = MusicVideoPlayer.shared.wantedSongID, wanted != MusicVideoPlayer.shared.shownSongID {
                try? await Task.sleep(for: .milliseconds(100))
                waited += 0.1
            }
            guard !Task.isCancelled, sidewaysLanding?.to == id else { return }
            if MusicVideoPlayer.shared.shownSongID == id {
                // Its own video took the square's place.
                sidewaysLanding = nil
            } else {
                withAnimation(.spring(duration: 0.6, bounce: 0.12)) { sidewaysLanding = nil }
            }
        }
    }

    /// Where the middle of a cover (or video) this wide lies, from the
    /// screen's edge: halfway to the controls, as the eye sees the half,
    /// as long as it keeps this clear of the safe area (the island). A
    /// video, wider, stays centered in the safe area.
    private static func landscapePlace(width: CGFloat, half: CGFloat, outer: CGFloat) -> CGFloat {
        let island: CGFloat = 20
        return min((outer + half) / 2, max(half / 2, outer + island + width / 2))
    }

    /// The cover's (or video's) size drawn, and shown alone and beside the
    /// lyrics: there, as wide as its half allows, the title row still
    /// fitting under. A video keeps that one size either way: only the
    /// title row comes and goes under it.
    private func landscapeCoverMetrics(in geometry: GeometryProxy, top: CGFloat, bottom: CGFloat, controlsWidth: CGFloat, video hasVideo: Bool)
        -> (side: CGFloat, rendered: CGSize, alone: CGSize, withLyrics: CGSize) {
        let insets = Self.deviceInsets
        let width = geometry.size.width - controlsWidth - insets.left - insets.right - 40
        let height = geometry.size.height - top - bottom - 76
        if hasVideo {
            let aspect = max(0.3, musicVideo.aspect)
            let side = max(120, min(width, aspect >= 1 ? height * aspect : height))
            let size = MusicVideoPlayer.videoSize(side: side)
            return (side, size, size, size)
        }
        let alone = max(140, min(width, geometry.size.height - top - bottom - 40))
        let withLyrics = max(120, min(width, height))
        let side = max(alone, withLyrics)
        return (side, CGSize(width: side, height: side), CGSize(width: alone, height: alone), CGSize(width: withLyrics, height: withLyrics))
    }

    /// Under the cover or video, sideways with the lyrics: the title,
    /// AirPlay and the menu.
    private var landscapeInfoRow: some View {
        HStack(alignment: .center, spacing: 0) {
            songText(titleFont: .title3.bold(), artistFont: .title3)
                .frame(maxWidth: .infinity, alignment: .leading)
            AirPlayRoutePicker()
                .frame(width: 44, height: 44)
            moreMenu
                .padding(.leading, 8)
        }
    }

    /// Cover or lyrics above the controls, like Music on iPhone.
    private func stackedLayout(in geometry: GeometryProxy) -> some View {
        let bleeds = bleedsArtwork(in: geometry)
        // This layout is the upright one: the video stands in for the cover
        // from its first frame, decided here rather than in the cover's
        // builder, which runs outside this body as the phone turns back.
        let hidesCover = motion.videoHidesCover
        return VStack(spacing: 0) {
            // Full-screen artwork rises behind the grabber, which then
            // floats over it.
            if !bleeds {
                grabber
                    .padding(.top, topSafePadding(from: geometry))
            }

            // The controls lie over the cover and lyrics' place, which
            // keeps its size: folding them only lowers the lyrics' bottom,
            // the cover (and a video landing on it) never moves.
            ZStack(alignment: .bottom) {
                NativePlayerModeTransition(
                    showsLyrics: playerVM.showsPanel,
                    contentID: PlayerModeContentID(
                        songID: playerVM.currentSong?.id,
                        previousSongID: playerVM.previousSongPreview?.id,
                        nextSongID: playerVM.nextSongPreview?.id,
                        isPlaying: playerVM.isPlaying,
                        showsLyrics: playerVM.showsPanel,
                        lyricsSurfaceReady: lyricsSurfaceReady,
                        songTitle: playerVM.currentSong?.title,
                        hasLRC: playerVM.currentSongHasLRC,
                        viewportSize: viewportSizeForContentID(geometry.size),
                        bleedsArtwork: bleeds,
                        hidesCover: hidesCover,
                        musicVideoRevision: musicVideo.revision
                    ),
                    anchors: transitionAnchors,
                    artwork: playerVM.currentSong?.artworkSource,
                    coverBottomInset: controlsHeight,
                    // The page reaches the folded controls; unfolded, its
                    // content keeps clear of them (see `ControlsFoldRoom`).
                    lyricsBottomInset: max(0, controlsHeight - ControlsMetrics.foldGain),
                    // The motion artwork behind stands in for the cover; it
                    // still swipes between songs.
                    cover: { coverContent(in: geometry, hidesCover: hidesCover) },
                    lyrics: {
                        lyricsModeContent(videoWidth: artworkBaseSize(for: geometry), pageWidth: geometry.size.width)
                            .padding(.top, bleeds ? max(0, grabberHeight(in: geometry) - Self.deviceInsets.top) : 0)
                            // Lined up with the title and controls below.
                            .frame(maxWidth: bleeds ? .infinity : stackedControlsWidth(in: geometry))
                            .frame(maxWidth: .infinity)
                            .modifier(ControlsFoldRoom(state: foldState, gain: ControlsMetrics.foldGain))
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                playbackSection(compact: foldsControls)
                    .padding(.horizontal, 28)
                    .frame(maxWidth: bleeds ? .infinity : stackedControlsWidth(in: geometry))
                    .padding(.bottom, bottomPadding)
            }
        }
        .animation(.spring(duration: 0.55, bounce: 0.14), value: foldsControls)
        .onChange(of: foldsControls, initial: true) { old, folds in
            // Shown already folded (or not): no fold to watch, and the
            // lyrics laid out once, not along a spring.
            var transaction = Transaction()
            transaction.disablesAnimations = old == folds
            withTransaction(transaction) { foldState.folds = folds }
        }
        .background {
            // Full-screen, the bottom settles a little darker: under the
            // cover's blur, so it shows only as that melts away.
            if bleeds {
                LinearGradient(
                    stops: [.init(color: .clear, location: 0.45), .init(color: .black.opacity(0.14), location: 0.72), .init(color: .black.opacity(0.34), location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if bleeds {
                grabber
                    .padding(.top, topSafePadding(from: geometry))
            }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
    }

    /// With the lyrics open the video moves to the small cover by the
    /// title, except on a wide screen, where the large one stays in sight.
    private func updateVideoPlace() {
        // Sideways the video keeps its place beside the lyrics too.
        musicVideo.isSuppressed = playerVM.showsPanel && !isWideLayout && !isShortLandscapeLayout
    }

    /// Full-Screen Artwork on an iPhone, under the lyrics: the cover stays
    /// behind them, dimmed like a motion artwork (whose video, when there's
    /// one, takes its place). The cover itself keeps its own blur.
    private func updateStill() {
        // The cover itself now stays behind the lyrics, under a veil.
        if motion.still != nil { motion.still = nil }
    }

    /// "Full-Screen Artwork" (Settings › Now Playing): on an iPhone held
    /// upright only. Sideways or on a wide screen the cover keeps its card.
    private func bleedsArtwork(in geometry: GeometryProxy) -> Bool {
        fullScreenArtwork && geometry.size.width < 600 && geometry.size.height > geometry.size.width
    }

    private func grabberHeight(in geometry: GeometryProxy) -> CGFloat {
        topSafePadding(from: geometry) + 24
    }

    /// An iPad, either way up (or a large window). One layout for every
    /// shape, so turning the iPad keeps every part in place: only their
    /// positions change, animated by UIKit (see `IPadPlayerCanvas`).
    ///
    /// Sideways, the cover and controls sit side by side; with the lyrics,
    /// they make a column at the leading edge and the lyrics take the rest.
    /// Upright, a large cover over the title and controls; with the lyrics,
    /// the cover and title become a header, the controls settle at the
    /// bottom and the lyrics take the width between.
    private func iPadLayout(in geometry: GeometryProxy) -> some View {
        let size = geometry.size
        let shows = playerVM.showsPanel
        let metrics = iPadMetrics(for: size, in: geometry)
        // Drawn once at the largest size the screen allows, then only
        // scaled: nothing is redrawn as the iPad turns, a window is resized
        // or the lyrics open.
        let rendered = max(metrics.largeCover, Self.iPadRenderedCover)
        let placements = iPadPlacements(metrics, rendered: rendered, showsLyrics: shows)
        // Shrunk to a header, a swipe on the cover would count several times
        // over (the pager measures in its own, unscaled points). Judged by
        // the size shown: the Mac's lyrics column keeps a large cover drawn
        // at under half its rendered size.
        let coverScale = placements[1].scale
        let pagesCover = rendered * coverScale >= 240
        let anchor = coverAnchorSize(rendered * artworkScale)

        let lyrics = PlayerPanelContent(playerVM: playerVM, lyricsReady: lyricsSurfaceReady || shows)
        let cover = FullscreenCoverPager(
            previousSong: playerVM.previousSongPreview,
            currentSong: playerVM.currentSong,
            nextSong: playerVM.nextSongPreview,
            artworkSize: rendered,
            artworkScale: artworkScale,
            allowsPaging: pagesCover,
            resetID: 0,
            transitionAnchors: transitionAnchors,
            onPrevious: { playerVM.previousTrack() },
            onNext: { playerVM.next() }
        )
        // The neighbouring covers wait just outside, beyond the shadow.
        .frame(width: rendered + 144, height: rendered)
        .mask { Rectangle().padding(.vertical, -90) }
        .overlay {
            NativePlayerTransitionAnchor(role: .large, anchors: transitionAnchors)
                .frame(width: anchor.width, height: anchor.height)
                .allowsHitTesting(false)
        }
        let info = songInfoRow
            .frame(width: metrics.controlsWidth)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
                if abs(height - tallInfoHeight) > 1 { tallInfoHeight = height }
            }
            .frame(maxHeight: .infinity)
        let playback = VStack(spacing: 0) {
            // Hidden (not removed) with the lyrics: the block keeps its height.
            NowPlayingLyricPreview(playerVM: playerVM, isActive: !shows)
                .opacity(shows ? 0 : 1)
                .allowsHitTesting(!shows)
                .accessibilityHidden(shows)
            playbackSection
        }
        .frame(width: metrics.controlsWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self, of: \.size.height) { height in
            if abs(height - tallPlaybackHeight) > 1 { tallPlaybackHeight = height }
        }
        .frame(maxHeight: .infinity)

        return ZStack(alignment: .top) {
            IPadPlayerCanvas(
                parts: [hosted(lyrics), hosted(cover), hosted(info), hosted(playback)],
                placements: placements
            )
            .animation(.spring(duration: 0.5, bounce: 0.06), value: shows)

            grabber
                .padding(.top, topSafePadding(from: geometry))
        }
        .frame(width: size.width, height: size.height)
    }

    /// A part of the iPad player, hosted on its own: it gets what the
    /// player's environment would have given it.
    private func hosted(_ content: some View) -> AnyView {
        AnyView(content
            .environment(\.colorScheme, .dark)
            .environment(\.appServicesStorage, servicesStorage)
            .modifier(StoredAppTint())
            .environmentObject(router)
            .environmentObject(playerVM)
            .environmentObject(libraryVM))
    }

    /// The iPad player's cover at its largest on this screen, either way
    /// up: a fixed size, whatever the window's.
    private static var iPadRenderedCover: CGFloat {
        let screen = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.screen.bounds.size }
            .first ?? CGSize(width: 834, height: 1194)
        return min(760, min(screen.width, screen.height) - 80).rounded()
    }

    private struct IPadMetrics {
        var size: CGSize
        var isWide: Bool
        var leading: CGFloat
        var trailing: CGFloat
        var top: CGFloat
        var usableWidth: CGFloat
        var usableHeight: CGFloat
        var controlsWidth: CGFloat
        var largeCover: CGFloat
        var infoHeight: CGFloat
        var playbackHeight: CGFloat
    }

    private func iPadMetrics(for size: CGSize, in geometry: GeometryProxy) -> IPadMetrics {
        let insets = Self.deviceInsets
        let isWide = size.width > size.height * 1.15
        let top = topSafePadding(from: geometry) + (isWide ? 24 : 30)
        let usableHeight = size.height - top - bottomPadding
        let usableWidth = size.width - insets.left - insets.right
        let infoHeight = tallInfoHeight
        let playbackHeight = tallPlaybackHeight
        var metrics = IPadMetrics(size: size, isWide: isWide, leading: insets.left, trailing: insets.right, top: top,
                                  usableWidth: usableWidth, usableHeight: usableHeight, controlsWidth: 0, largeCover: 0,
                                  infoHeight: infoHeight, playbackHeight: playbackHeight)
        if isWide {
            metrics.controlsWidth = min(500, max(320, (usableWidth * 0.4).rounded()))
            metrics.largeCover = max(160, min(usableHeight - 48, usableWidth - metrics.controlsWidth - 56 - 72, 720)).rounded()
        } else {
            let contentWidth = min(usableWidth - 80, 820)
            let header = min(220, max(132, (contentWidth * 0.26).rounded()))
            metrics.controlsWidth = min(600, contentWidth - header - 24)
            // A short window keeps what room it has: the group never runs
            // off the bottom.
            metrics.largeCover = max(120, min(contentWidth, usableHeight - 34 - infoHeight - 14 - playbackHeight - 12, 760)).rounded()
        }
        return metrics
    }

    /// Lyrics, cover, title, controls.
    private func iPadPlacements(_ m: IPadMetrics, rendered: CGFloat, showsLyrics shows: Bool) -> [IPadPlayerPlacement] {
        let coverBox = CGSize(width: rendered + 144, height: rendered)
        let infoBox = CGSize(width: m.controlsWidth, height: m.infoHeight + 20)
        let playbackBox = CGSize(width: m.controlsWidth, height: m.playbackHeight + 20)
        let midY = m.top + m.usableHeight / 2

        if m.isWide {
            // Without lyrics: cover and controls side by side, centered.
            let gap: CGFloat = 56
            let large = m.largeCover
            let groupX = m.leading + (m.usableWidth - (large + gap + m.controlsWidth)) / 2
            let blockHeight = m.infoHeight + 14 + m.playbackHeight
            let controlsX = groupX + large + gap + m.controlsWidth / 2
            let blockTop = max(m.top, midY - blockHeight / 2)

            // With them: the cover over the controls, in a column. A short
            // window has no room for the cover there: it fades out.
            let margin: CGFloat = 36
            let columnX = m.leading + margin + m.controlsWidth / 2
            let columnGap: CGFloat = 24
            let room = min(m.controlsWidth - 40, m.usableHeight - blockHeight - columnGap)
            let keepsCover = room >= 150
            let small = keepsCover ? room.rounded() : large * 0.6
            let columnTop = keepsCover
                ? m.top + max(0, (m.usableHeight - (small + columnGap + blockHeight)) / 2)
                : m.top + max(0, (m.usableHeight - blockHeight) / 2) - small - columnGap
            let columnBlockTop = keepsCover ? columnTop + small + columnGap : m.top + max(0, (m.usableHeight - blockHeight) / 2)

            let lyricsLeading = m.leading + margin + m.controlsWidth + 40
            let lyricsWidth = max(0, m.size.width - m.trailing - lyricsLeading - 24)
            let lyricsCenter = CGPoint(x: lyricsLeading + lyricsWidth / 2 + (shows ? 0 : 60), y: midY)

            let coverCenter = shows && keepsCover
                ? CGPoint(x: columnX, y: columnTop + small / 2)
                : CGPoint(x: groupX + large / 2, y: midY)
            let infoY = (shows ? columnBlockTop : blockTop) + m.infoHeight / 2
            let playbackY = (shows ? columnBlockTop : blockTop) + m.infoHeight + 14 + m.playbackHeight / 2
            let x = shows ? columnX : controlsX
            return [
                IPadPlayerPlacement(center: lyricsCenter, size: CGSize(width: lyricsWidth, height: m.usableHeight),
                                    alpha: shows ? 1 : 0, isInteractive: shows),
                IPadPlayerPlacement(center: coverCenter, size: coverBox, scale: (shows ? small : large) / rendered,
                                    alpha: shows && !keepsCover ? 0 : 1, isInteractive: !(shows && !keepsCover)),
                IPadPlayerPlacement(center: CGPoint(x: x, y: infoY), size: infoBox),
                IPadPlayerPlacement(center: CGPoint(x: x, y: playbackY), size: playbackBox),
            ]
        }

        let contentWidth = min(m.usableWidth - 80, 820)
        let leading = m.leading + (m.usableWidth - contentWidth) / 2
        let centerX = leading + contentWidth / 2
        let header = min(220, max(132, (contentWidth * 0.26).rounded()))
        let cover = m.largeCover

        // Without lyrics: cover, title, controls, centered as one group.
        let groupHeight = cover + 34 + m.infoHeight + 14 + m.playbackHeight
        let groupTop = m.top + max(0, (m.usableHeight - groupHeight) / 2)
        // With them: cover and title in a header, controls at the bottom.
        let lyricsTop = m.top + header + 16
        // The faded line preview at the top of the controls lies under them.
        let lyricsBottom = m.top + m.usableHeight - m.playbackHeight + 34
        let lyricsHeight = max(0, lyricsBottom - lyricsTop)

        let coverCenter = shows
            ? CGPoint(x: leading + header / 2, y: m.top + header / 2)
            : CGPoint(x: centerX, y: groupTop + cover / 2)
        let infoCenter = shows
            ? CGPoint(x: leading + header + 24 + m.controlsWidth / 2, y: m.top + header / 2)
            : CGPoint(x: centerX, y: groupTop + cover + 34 + m.infoHeight / 2)
        let playbackCenter = shows
            ? CGPoint(x: centerX, y: m.top + m.usableHeight - m.playbackHeight / 2)
            : CGPoint(x: centerX, y: groupTop + cover + 34 + m.infoHeight + 14 + m.playbackHeight / 2)
        return [
            IPadPlayerPlacement(center: CGPoint(x: centerX, y: lyricsTop + lyricsHeight / 2 + (shows ? 0 : 50)),
                                size: CGSize(width: contentWidth, height: lyricsHeight),
                                alpha: shows ? 1 : 0, isInteractive: shows),
            IPadPlayerPlacement(center: coverCenter, size: coverBox, scale: (shows ? header : cover) / rendered),
            IPadPlayerPlacement(center: infoCenter, size: infoBox),
            IPadPlayerPlacement(center: playbackCenter, size: playbackBox),
        ]
    }

    private var bottomPadding: CGFloat {
        max(28, Self.deviceInsets.bottom + 10)
    }

    private func viewportSizeForContentID(_ size: CGSize) -> CGSize {
        let step: CGFloat = 24
        return CGSize(width: floor(size.width / step) * step, height: floor(size.height / step) * step)
    }

    @ViewBuilder
    private var grabber: some View {
        if MacApp.isActive {
            // No drag and no button on the Mac: Escape (the Controls menu),
            // the swipe and the player bar close it. Kept in place so the layout doesn't move.
            Button("Close Now Playing") {
                playerVM.dismissPlayer()
            }
            .frame(width: 34, height: 34)
            .opacity(0)
            .allowsHitTesting(false)
        } else {
            touchGrabber
        }
    }

    private var touchGrabber: some View {
        Button {
            playerVM.dismissPlayer()
        } label: {
            Capsule()
                .fill(.white.opacity(0.4))
                .frame(width: 36, height: 5)
                .frame(width: 120, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close Now Playing")
    }

    private func topSafePadding(from geometry: GeometryProxy) -> CGFloat {
        // The iPhone Duo's cover display keeps its status bar on the side.
        max(Self.deviceInsets.top + 4, 12)
    }

    /// The phone turned with its top to the right (the interface's
    /// landscape left). The device's own orientation first: it is already
    /// the new one while the screen turns, when the interface's isn't yet.
    static var isTopOnTheRight: Bool {
        switch UIDevice.current.orientation {
        case .landscapeRight: return true
        case .landscapeLeft: return false
        default:
            return UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.effectiveGeometry.interfaceOrientation == .landscapeLeft
        }
    }

    /// Posted by the player's card inside the screen's turn animation,
    /// just before the new layout is laid out: the sides swap with it.
    static let interfaceWillTurn = Notification.Name("PlayerViewInterfaceWillTurn")

    /// The screen's insets, fixed: the card moves away from the screen's
    /// edges while it closes, and following its live safe area made the
    /// whole layout jump as soon as it left the top.
    static var deviceInsets: UIEdgeInsets {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            // One that's hidden may not have turned with the phone.
            .filter { !$0.isHidden }
        // Sideways, the top inset can be zero: any window on screen will do,
        // as long as the grabber stays out of the status bar (which takes its
        // taps on an iPad).
        guard let window = windows.first(where: { $0.safeAreaInsets.top > 0 }) ?? windows.first(where: \.isKeyWindow) else {
            return UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
        }
        var insets = window.safeAreaInsets
        insets.top = max(insets.top, window.windowScene?.statusBarManager?.statusBarFrame.height ?? 0)
        return insets
    }

    @ViewBuilder
    private func coverContent(in geometry: GeometryProxy, hidesCover: Bool) -> some View {
        if bleedsArtwork(in: geometry) {
            fullScreenCoverContent(in: geometry, hidesCover: hidesCover)
        } else {
            cardCoverContent(in: geometry, hidesCover: hidesCover)
        }
    }

    /// The artwork edge to edge from the top of the screen, its lower part
    /// melting into the player's colors; the title and lyrics preview sit
    /// on the melt, like Music's motion artwork.
    private func fullScreenCoverContent(in geometry: GeometryProxy, hidesCover: Bool) -> some View {
        let width = geometry.size.width
        // Just under the status bar; the mirrored blur fills above.
        let lift = topSafePadding(from: geometry) + 14
        // The pager reaches down to the title: the whole cover area swipes.
        let reach = width * 0.4
        return ZStack(alignment: .top) {
            FullscreenCoverPager(
                previousSong: playerVM.previousSongPreview,
                currentSong: playerVM.currentSong,
                nextSong: playerVM.nextSongPreview,
                artworkSize: width,
                artworkScale: 1,
                allowsPaging: true,
                resetID: 0,
                bleeds: true,
                bleedLift: lift,
                transitionAnchors: transitionAnchors,
                onPrevious: { playerVM.previousTrack() },
                onNext: { playerVM.next() }
            )
            .frame(width: width, height: width + reach)
            .modifier(MotionCoverFade(hidden: hidesCover))
            .overlay(alignment: .top) {
                NativePlayerTransitionAnchor(role: .large, anchors: transitionAnchors)
                    .frame(width: width, height: width)
                    .allowsHitTesting(false)
            }
            .padding(.top, lift)

            // Keeps the status bar and grabber readable on light artwork.
            LinearGradient(stops: [.init(color: .black.opacity(0.22), location: 0), .init(color: .black.opacity(0.08), location: 0.5), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: grabberHeight(in: geometry) + 80)
                .allowsHitTesting(false)


            VStack(spacing: 0) {
                Spacer(minLength: 0)
                songInfoRow
                    .padding(.horizontal, 28)
                    .padding(.bottom, 14)
                NowPlayingLyricPreview(playerVM: playerVM)
                    .padding(.horizontal, 28)
            }
            .shadow(color: .black.opacity(0.18), radius: 10, y: 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func cardCoverContent(in geometry: GeometryProxy, hidesCover: Bool) -> some View {
        let artworkSize = artworkBaseSize(for: geometry)

        // The title sits right above the scrubber, like Music; the cover is
        // centered in whatever height is left.
        return VStack(spacing: 0) {
            Spacer(minLength: 8)

            FullscreenCoverPager(
                previousSong: playerVM.previousSongPreview,
                currentSong: playerVM.currentSong,
                nextSong: playerVM.nextSongPreview,
                artworkSize: artworkSize,
                artworkScale: artworkScale,
                allowsPaging: true,
                resetID: playerVM.showsPanel ? 1 : 0,
                transitionAnchors: transitionAnchors,
                onPrevious: { playerVM.previousTrack() },
                onNext: { playerVM.next() }
            )
            .frame(width: geometry.size.width, height: artworkSize + 72)
            .modifier(MotionCoverFade(hidden: hidesCover))
            .overlay {
                NativePlayerTransitionAnchor(role: .large, anchors: transitionAnchors)
                    .frame(width: coverAnchorSize(artworkSize * artworkScale).width, height: coverAnchorSize(artworkSize * artworkScale).height)
                    .allowsHitTesting(false)
            }

            Spacer(minLength: 8)

            songInfoRow
                .padding(.horizontal, 28)
                .padding(.bottom, 14)
                .frame(maxWidth: stackedControlsWidth(in: geometry))

            NowPlayingLyricPreview(playerVM: playerVM)
                .padding(.horizontal, 28)
                .frame(maxWidth: stackedControlsWidth(in: geometry))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// On a large screen held upright the title and controls keep to the
    /// cover's width, as on a phone, instead of spanning the screen.
    private func stackedControlsWidth(in geometry: GeometryProxy) -> CGFloat {
        guard LargeScreen.contains(geometry.size) else { return .infinity }
        return max(artworkBaseSize(for: geometry), 480) + 56
    }

    private var lyricsModeContent: some View { lyricsModeContent(videoWidth: nil, pageWidth: 0) }

    /// The current song's music video plays (upright player): it keeps its
    /// size and moves up, the title and menu under it, the lyrics below.
    private func lyricsModeContent(videoWidth: CGFloat?, pageWidth: CGFloat) -> some View {
        // Upright (a width given): a tap on the cover brings the video up,
        // a tap on the video sends the cover back to the corner. The header
        // follows the video itself: this page is only rebuilt in one go.
        VStack(spacing: 0) {
            if let videoWidth {
                LyricsNowPlayingHeader(
                    song: playerVM.currentSong,
                    videoWidth: videoWidth,
                    pageWidth: pageWidth,
                    previous: playerVM.previousSongPreview,
                    next: playerVM.nextSongPreview,
                    artwork: AnyView(NativeCompactPlayerArtwork(artwork: playerVM.currentSong?.artworkSource, anchors: transitionAnchors)),
                    compactText: AnyView(songText(titleFont: .headline, artistFont: .subheadline)),
                    compactMenu: AnyView(moreMenu),
                    infoRow: AnyView(videoInfoRow),
                    onTap: toggleVideo,
                    onPrevious: { playerVM.previousTrack() },
                    onNext: { playerVM.next() }
                )
                .padding(.top, 14)
            } else {
                compactNowPlayingHeader(tapsVideo: false)
                    .padding(.top, 14)
                    .padding(.horizontal, 24)
            }

            PlayerPanelContent(playerVM: playerVM, lyricsReady: lyricsSurfaceReady || playerVM.showsPanel)
                .padding(.top, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var showsVideoHeader: Bool {
        guard let id = playerVM.currentSong?.id else { return false }
        return musicVideo.shownSongID == id
    }

    private func toggleVideo() {
        guard let song = playerVM.currentSong, MusicVideoFeature.isAvailable else { return }
        MusicVideoPlayer.shared.toggle(for: song)
    }

    private func compactNowPlayingHeader(tapsVideo: Bool) -> some View {
        HStack(spacing: 12) {
            NativeCompactPlayerArtwork(
                artwork: playerVM.currentSong?.artworkSource,
                anchors: transitionAnchors
            )
            .frame(width: 56, height: 56)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onTapGesture { if tapsVideo { toggleVideo() } }
            .allowsHitTesting(tapsVideo && MusicVideoFeature.isAvailable)
            .shadow(color: .black.opacity(0.26), radius: 12, y: 7)

            songText(titleFont: .headline, artistFont: .subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)

            moreMenu
        }
        .frame(height: 60)
    }

    private var songInfoRow: some View { songInfoRow(showsArtwork: false) }

    /// Under the clip, over the lyrics: AirPlay joins the menu while its
    /// row below is folded away (see `foldsControls`).
    private var videoInfoRow: some View {
        HStack(alignment: .center, spacing: 0) {
            songText(titleFont: .title3.bold(), artistFont: .title3)
                .frame(maxWidth: .infinity, alignment: .leading)
            FoldedAirPlay(state: foldState)
            moreMenu
                .padding(.leading, 12)
        }
    }

    /// The music video stands in for the cover: flights land on its shape.
    private func coverAnchorSize(_ side: CGFloat) -> CGSize {
        guard let id = playerVM.currentSong?.id, musicVideo.shownSongID == id else { return CGSize(width: side, height: side) }
        return MusicVideoPlayer.videoSize(side: side)
    }

    /// With the lyrics where the cover was, a small cover beside the title
    /// and artist keeps the song in sight, as tall as the two lines.
    private func songInfoRow(showsArtwork: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if showsArtwork {
                // The flying cover lands here (see `CoverFlightOverlay`).
                NativeCompactPlayerArtwork(artwork: playerVM.currentSong?.artworkSource, anchors: transitionAnchors)
                    .frame(width: 52, height: 52)
                    .overlay {
                        NativePlayerTransitionAnchor(role: .compact, anchors: flightAnchors)
                            .allowsHitTesting(false)
                    }
                    .transition(.identity)
            }
            songText(titleFont: .title3.bold(), artistFont: .title3)
                .frame(maxWidth: .infinity, alignment: .leading)
            moreMenu
        }
    }

    private func songText(titleFont: Font, artistFont: Font) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(playerVM.currentSong?.title.titleDisplay ?? String(localized: "Not Playing"))
                .font(titleFont)
                .foregroundStyle(.white)
                .lineLimit(1)

            Button {
                goToArtist()
            } label: {
                Text(playerVM.currentSong?.artist.artistDisplay ?? "")
                    .font(artistFont)
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(currentArtist == nil)
        }
        .id(playerVM.currentSong?.id)
        .transition(.opacity)
        .animation(.easeInOut(duration: 0.2), value: playerVM.currentSong?.id)
    }

    private var playbackSection: some View { playbackSection(compact: false) }

    /// With a clip over the lyrics on an upright phone, the controls fold
    /// into one row so more lines show: Lyrics and Up Next slide in beside
    /// the transport, AirPlay moves up by the title.
    /// The controls' height as when unfolded, worked out rather than
    /// measured: a measure taken while they fold (or under a keyboard)
    /// left the lyrics' room wrong.
    private var controlsHeight: CGFloat {
        guard seekHeight > 0 else { return 0 }
        return seekHeight + ControlsMetrics.row + ControlsMetrics.rowTop
            + ControlsMetrics.lowerRow + ControlsMetrics.lowerRowTop + bottomPadding
    }

    private var foldsControls: Bool {
        guard playerVM.showsPanel, showsVideoHeader else { return false }
        let mode = MusicVideoCompactControls(rawValue: compactControls) ?? .fallback
        return mode.folds(aspect: musicVideo.aspect)
    }

    /// The controls' rows, unfolded and folded: what folding gives the
    /// lyrics, and what the cover is kept from (so it never moves).
    private enum ControlsMetrics {
        static let row: CGFloat = 80, rowTop: CGFloat = 20
        static let foldedRow: CGFloat = 64, foldedRowTop: CGFloat = 8
        static let lowerRow: CGFloat = 44, lowerRowTop: CGFloat = 26
        static let foldGain = row + rowTop + lowerRow + lowerRowTop - foldedRow - foldedRowTop
    }

    private func playbackSection(compact: Bool, hidesSeek: Bool = false) -> some View {
        VStack(spacing: 0) {
            PlayerSeekSection(
                playerService: playerVM.playerService,
                scrubbingTime: $scrubbingTime,
                onSeek: { playerVM.seek(to: $0) }
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { seekHeight = $0 }
            // Folded away, it fades where it is (held by its foot) while
            // what's above takes its room.
            .frame(height: hidesSeek ? 0 : nil, alignment: .bottom)
            .opacity(hidesSeek ? 0 : 1)
            .allowsHitTesting(!hidesSeek)

            HStack(spacing: 0) {
                if compact {
                    lyricsToggle
                        .matchedGeometryEffect(id: "lyrics", in: controlsSpace)
                        .frame(width: 56)
                }

                PlaybackControlButton(
                    icon: "backward.fill",
                    fontSize: 30,
                    frameSize: 64,
                    action: { playerVM.previous() },
                    longPressAction: { seek(by: -10) }
                )
                .scaleEffect(compact ? 0.82 : 1)
                .frame(maxWidth: .infinity)

                Button {
                    playerVM.togglePlayPause()
                } label: {
                    Image(systemName: playerVM.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 44, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .frame(width: 80, height: 80)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlayerIconButtonStyle())
                .accessibilityLabel(playerVM.isPlaying ? "Pause" : "Play")
                .scaleEffect(compact ? 0.78 : 1)
                .frame(maxWidth: .infinity)

                PlaybackControlButton(
                    icon: "forward.fill",
                    fontSize: 30,
                    frameSize: 64,
                    action: { playerVM.next() },
                    longPressAction: { seek(by: 10) }
                )
                .scaleEffect(compact ? 0.82 : 1)
                .frame(maxWidth: .infinity)

                if compact {
                    queueToggle
                        .matchedGeometryEffect(id: "queue", in: controlsSpace)
                        .frame(width: 56)
                }
            }
            .frame(height: compact ? ControlsMetrics.foldedRow : ControlsMetrics.row)
            .foregroundStyle(.white)
            .padding(.top, compact ? ControlsMetrics.foldedRowTop : ControlsMetrics.rowTop)

            if !compact {
                HStack {
                    lyricsToggle
                        .matchedGeometryEffect(id: "lyrics", in: controlsSpace)
                        .frame(maxWidth: .infinity)

                    AirPlayRoutePicker()
                        .frame(width: 44, height: 44)
                        .frame(maxWidth: .infinity)

                    queueToggle
                        .matchedGeometryEffect(id: "queue", in: controlsSpace)
                        .frame(maxWidth: .infinity)
                }
                .frame(height: ControlsMetrics.lowerRow)
                .padding(.top, ControlsMetrics.lowerRowTop)
            }
        }
    }

    private var lyricsToggle: some View {
        playerToggleButton("quote.bubble", activeSymbol: "quote.bubble.fill", isActive: playerVM.showLyrics, label: "Lyrics") {
            // The line under the title grows into the lyrics, and their
            // current line shrinks back into it as they close. From Up
            // Next, the header stays: the pages only cross-fade.
            if playerVM.showLyrics {
                LyricPreviewFlight.shared.armReturn()
            } else if !playerVM.showsQueue {
                LyricPreviewFlight.shared.arm()
            }
            playerVM.showLyrics.toggle()
            if playerVM.showLyrics { lyricsSurfaceReady = true }
        }
    }

    private var queueToggle: some View {
        // Where the lyrics go, under the same small header (as in Music).
        playerToggleButton("list.bullet", activeSymbol: "list.bullet", isActive: playerVM.showsQueue, label: "Up Next") {
            playerVM.showsQueue.toggle()
            if playerVM.showsQueue { lyricsSurfaceReady = true }
        }
    }

    private func playerToggleButton(_ symbol: String, activeSymbol: String, isActive: Bool, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: isActive ? activeSymbol : symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(isActive ? .black : .white.opacity(0.75))
                .frame(width: 40, height: 40)
                .background {
                    Circle()
                        .fill(.white.opacity(isActive ? 0.92 : 0))
                }
                .contentShape(Circle())
                .animation(.snappy(duration: 0.25), value: isActive)
        }
        .buttonStyle(PlayerIconButtonStyle())
        .accessibilityLabel(label)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var currentArtist: Artist? {
        playerVM.currentSong.flatMap(libraryVM.artist(for:))
    }

    private var currentAlbum: Album? {
        playerVM.currentSong.flatMap(libraryVM.album(containing:))
    }

    private func goToArtist() {
        guard let artist = currentArtist else { return }
        playerVM.dismissPlayer()
        router.open(.artist(artist.name))
    }

    private var moreMenu: some View {
        Menu {
            if let song = playerVM.currentSong {
                // Destructive rows together at the top, the far end from the button.
                Section {
                    if playerVM.currentSongHasLRC {
                        Button(LyricsGenerator.isGenerated(storedPath: song.lrcFilePath) ? String(localized: "Delete AI Lyrics") : String(localized: "Remove LRC"), destructiveImage: "text.badge.xmark") {
                            libraryVM.libraryService.removeLRCLyrics(for: song)
                        }
                    }
                    if playerVM.currentSongHasWordSync, playerVM.currentLyrics?.hasTimedLyrics == true {
                        Button(String(localized: "Delete Word by Word Sync"), destructiveImage: "text.word.spacing") {
                            WordSyncStore.delete(for: song.id)
                        }
                    }
                }
                Section {
                    if let album = currentAlbum, !album.isSingle {
                        Button("Go to Album", systemImage: "square.stack") {
                            playerVM.dismissPlayer()
                            router.open(.album(album.id))
                        }
                    }
                    if currentArtist != nil {
                        Button("Go to Artist", systemImage: "music.microphone") { goToArtist() }
                    }
                    if MashupLibrary.canEdit(song) {
                        Button("Open in Mashup", systemImage: "waveform.and.mic") { MashupLibrary.edit(song) }
                    }
                    if RemixLibrary.canEdit(song) {
                        Button("Open in Remix", systemImage: "slider.vertical.3") { RemixLibrary.edit(song) }
                    }
                }
                Section {
                    Button("Add to Playlist…", systemImage: "text.badge.plus") {
                        playlistPickerSong = song
                    }
                    if song.isRemote { ServerDownloadMenuItem(song: song) }
                }
                if motionArtwork, motion.video != nil || motion.isHiddenForAlbum {
                    Section {
                        if motion.isHiddenForAlbum {
                            Button("Show Video for This Album", systemImage: "play.rectangle") {
                                motion.setHidden(false, forAlbumOf: song)
                            }
                        } else {
                            Button("Hide Video for This Album", systemImage: "rectangle.slash") {
                                motion.setHidden(true, forAlbumOf: song)
                            }
                        }
                    }
                }
                Section {
                    Button("Associate LRC…", systemImage: "text.quote") {
                        libraryVM.beginLyricsAssociation(for: song)
                        router.importer = .lyricsFile
                    }
                }
                if let lyrics = playerVM.currentLyrics, !lyrics.hasTimedLyrics, lyrics.hasPlainText, AIFeatures.isAvailable {
                    Section {
                        Button("Sync with AI", systemImage: "sparkles") {
                            WordSyncGenerator.shared.syncPlain(song, lyrics: lyrics, in: libraryVM.libraryService)
                            showLyricsIfHidden()
                        }
                    }
                }
                if let lyrics = playerVM.currentLyrics, lyrics.hasTimedLyrics {
                    Section {
                        if playerVM.currentSongHasWordSync {
                            if playerVM.currentWordSyncHidden {
                                Button("Show Word by Word Sync", systemImage: "eye") {
                                    WordSyncStore.setHidden(false, for: song.id)
                                }
                            } else {
                                Button("Hide Word by Word Sync", systemImage: "eye.slash") {
                                    WordSyncStore.setHidden(true, for: song.id)
                                }
                            }
                        } else if AIFeatures.isAvailable {
                            Button("Sync Word by Word", systemImage: "text.word.spacing") {
                                // The file's lines: the timings are saved against them.
                                WordSyncGenerator.shared.sync(song, lyrics: playerVM.rawLyrics ?? lyrics, in: libraryVM.libraryService)
                                showLyricsIfHidden()
                            }
                        }
                        TranslateLyricsMenuItem(onTranslate: showLyricsIfHidden, onAskLanguage: { picksTranslation = true })
                    }
                }
                // Nearest the button: the Assistant, about what's playing.
                Section {
                    Button("Ask About This Song", systemImage: "sparkles") {
                        AssistantEngines.prewarm()
                        asksAboutSong = true
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(.white.opacity(0.16), in: Circle())
                .contentShape(Circle())
        }
        .menuOrder(.fixed)
        // A menu's rows are built once: rebuilt when a song's video is
        // turned on or off, so the right rows show at the next tap.
        .id(musicVideo.revision)
        .tint(playerVM.currentSong?.coverMenuTint ?? .white)
        .disabled(playerVM.currentSong == nil)
        .accessibilityLabel("More")
    }

    private func showLyricsIfHidden() {
        guard !playerVM.showLyrics else { return }
        playerVM.showLyrics = true
        lyricsSurfaceReady = true
    }

    private func seek(by delta: TimeInterval) {
        playerVM.skip(by: delta)
    }

    /// As wide as the margins allow, up to what still leaves room for the
    /// title and controls below (the iPhone Duo's cover display is short).
    private func artworkBaseSize(for geometry: GeometryProxy) -> CGFloat {
        let maxArtwork: CGFloat = LargeScreen.contains(geometry.size) ? 600 : 400
        // Grabber, title row and controls: about 330 points plus the insets;
        // the pager adds 72 around the cover for its shadow.
        let room = geometry.size.height - topSafePadding(from: geometry) - bottomPadding - 330 - 72
        return max(200, min(geometry.size.width - 56, geometry.size.height * 0.45, room, maxArtwork))
    }

    /// Apple Music shrinks the cover while paused.
    private var artworkScale: CGFloat {
        playerVM.isPlaying ? 1 : 0.82
    }
}

/// What the "Add to Playlist" sheet adds: a song, or an album's or a
/// playlist's songs.
struct PlaylistPickTarget: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let artwork: ArtworkSource?
    let songs: [Song]
    /// The playlist the songs come from: not offered.
    var excluding: UUID?

    static func song(_ song: Song) -> PlaylistPickTarget {
        PlaylistPickTarget(id: "song-\(song.id)", title: song.title.titleDisplay, subtitle: song.artist.artistDisplay,
                           artwork: song.artworkSource, songs: [song])
    }

    static func album(_ album: Album) -> PlaylistPickTarget {
        PlaylistPickTarget(id: "album-\(album.id)", title: album.title.titleDisplay, subtitle: album.artist.artistDisplay,
                           artwork: album.artworkSource, songs: album.songs)
    }

    @MainActor static func playlist(_ playlist: Playlist, in libraryVM: LibraryViewModel) -> PlaylistPickTarget {
        let songs = libraryVM.songs(in: playlist)
        return PlaylistPickTarget(id: "playlist-\(playlist.id)", title: playlist.name,
                                  subtitle: songs.isEmpty ? String(localized: "No Songs") : String(localized: "\(songs.count) songs"),
                                  artwork: libraryVM.playlistArtwork(playlist), songs: songs, excluding: playlist.id)
    }
}

/// "Add to Playlist" for one song (player, mini player, song menus).
struct PlayerPlaylistPickerSheet: View {
    let song: Song

    var body: some View {
        PlaylistPickerSheet(target: .song(song))
    }
}

/// "Add to Playlist" sheet: every playlist, ticked when it holds the song
/// (or all of an album's), half-ticked when it holds some of them.
/// Ticking and unticking are only applied with the check button, so a song
/// moves from one playlist to another in one go. Creating a playlist
/// happens inline so it works while the player is covering the app.
struct PlaylistPickerSheet: View {
    let target: PlaylistPickTarget
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @Environment(\.dismiss) private var dismiss
    /// The playlists ticked now; `nil` until read from the library.
    @State private var ticked: Set<UUID>?

    private var playlists: [Playlist] {
        libraryVM.editablePlaylists.filter { $0.id != target.excluding }
    }

    private var songIDs: Set<UUID> { Set(target.songs.map(\.id)) }

    /// Playlists holding every song.
    private var holding: Set<UUID> {
        let ids = songIDs
        guard !ids.isEmpty else { return [] }
        return Set(playlists.filter { ids.isSubset(of: $0.songs) }.map(\.id))
    }

    /// Playlists holding some of the songs, not all.
    private var holdingSome: Set<UUID> {
        let ids = songIDs
        return Set(playlists.filter { !ids.isDisjoint(with: $0.songs) && !ids.isSubset(of: $0.songs) }.map(\.id))
    }

    private var selection: Set<UUID> { ticked ?? holding }

    var body: some View {
        let some = holdingSome
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        ArtworkImage(source: target.artwork, cornerRadius: 6, points: 56)
                            .frame(width: 56, height: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(target.title)
                                .font(.headline)
                                .lineLimit(1)
                            Text(target.subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }

                Section {
                    NavigationLink {
                        PlaylistEditorView(request: PlaylistEditorRequest(playlistID: nil, songs: target.songs), isPushed: true) {
                            apply()
                            dismiss()
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus")
                                .font(.title3.weight(.medium))
                                .frame(width: 48, height: 48)
                                .background(.quaternary, in: .rect(cornerRadius: 6))
                            Text("New Playlist…")
                        }
                        .foregroundStyle(.primary)
                    }

                    ForEach(playlists) { playlist in
                        let isTicked = selection.contains(playlist.id)
                        // A playlist holding part of the songs says so; a
                        // tap ticks it (the rest is added), another leaves
                        // it as it was.
                        let isPartial = !isTicked && some.contains(playlist.id)
                        Button {
                            var next = selection
                            if isTicked { next.remove(playlist.id) } else { next.insert(playlist.id) }
                            ticked = next
                        } label: {
                            HStack(spacing: 12) {
                                ArtworkImage(source: libraryVM.playlistArtwork(playlist), cornerRadius: 6, points: 48, placeholderSymbol: "music.note.list")
                                    .frame(width: 48, height: 48)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(playlist.name)
                                        .lineLimit(1)
                                    (playlist.songs.isEmpty ? Text("No Songs") : Text("\(playlist.songs.count) songs"))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: isTicked ? "checkmark.circle.fill" : isPartial ? "minus.circle.fill" : "circle")
                                    .font(.title2)
                                    .foregroundStyle(isTicked || isPartial ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            .foregroundStyle(.primary)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isTicked ? .isSelected : [])
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: ticked)
            .navigationTitle("Add to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") {
                        apply()
                        dismiss()
                    }
                    .disabled(ticked == nil || ticked == holding)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// Adds the songs where they were ticked (only those missing), takes
    /// them out where they were unticked.
    private func apply() {
        guard let ticked else { return }
        let before = holding
        for id in ticked.subtracting(before) {
            let held = libraryVM.editablePlaylists.first { $0.id == id }.map { Set($0.songs) } ?? []
            for song in target.songs where !held.contains(song.id) {
                libraryVM.addToPlaylist(songId: song.id, playlistId: id)
            }
        }
        for id in before.subtracting(ticked) {
            for song in target.songs { libraryVM.removeFromPlaylist(songId: song.id, playlistId: id) }
        }
    }
}

/// Whether the controls are folded into one row (see `foldsControls`).
@MainActor
final class ControlsFoldState: ObservableObject {
    @Published var folds = false
}

/// The lyrics' bottom over the controls: it follows them as they fold
/// and unfold, with their spring, instead of moving in one frame (the
/// page's own bottom lay outside the animation, and the lines below the
/// current one were cut off, or popped in, all at once).
private struct ControlsFoldRoom: ViewModifier {
    @ObservedObject var state: ControlsFoldState
    let gain: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.bottom, state.folds ? 0 : gain)
            .animation(.spring(duration: 0.55, bounce: 0.14), value: state.folds)
    }
}

/// AirPlay beside the ··· menu while its row below is folded away.
private struct FoldedAirPlay: View {
    @ObservedObject var state: ControlsFoldState

    var body: some View {
        let folds = state.folds
        AirPlayRoutePicker()
            .frame(width: 44, height: 44)
            .scaleEffect(folds ? 1 : 0.5)
            .opacity(folds ? 1 : 0)
            .frame(width: folds ? 50 : 0)
            .allowsHitTesting(folds)
            .accessibilityHidden(!folds)
            .animation(.spring(duration: 0.55, bounce: 0.14), value: folds)
    }
}

private struct PlayerModeContentID: Equatable {
    let songID: UUID?
    let previousSongID: UUID?
    let nextSongID: UUID?
    let isPlaying: Bool
    let showsLyrics: Bool
    let lyricsSurfaceReady: Bool
    let songTitle: String?
    let hasLRC: Bool
    let viewportSize: CGSize
    let bleedsArtwork: Bool
    var hidesCover: Bool
    /// A song's music video turned on or off: the ··· menu's rows change.
    var musicVideoRevision = 0
}

/// The motion artwork behind stands in for the cover, which still swipes
/// between songs; the title and lyrics preview stay.
private struct MotionCoverFade: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        content
            .opacity(hidden ? 0 : 1)
            .animation(.easeInOut(duration: 0.5), value: hidden)
    }
}

@MainActor
final class PlayerModeTransitionAnchors: ObservableObject {
    /// The Now Playing screen's anchors, also read by its presentation morph.
    static let nowPlaying = PlayerModeTransitionAnchors()

    enum Role {
        case large
        case compact
    }

    /// Every anchor registered for a role, newest last: a layout SwiftUI
    /// builds and throws away (in the middle of a rotation) registers one
    /// that never reaches the screen, and must not hide the one that did.
    private var largeViews = NSHashTable<UIView>.weakObjects()
    private var compactViews = NSHashTable<UIView>.weakObjects()
    private weak var lastLarge: UIView?
    private weak var lastCompact: UIView?

    var largeView: UIView? {
        get { Self.onScreen(lastLarge, among: largeViews) }
        set { Self.add(newValue, to: largeViews, last: &lastLarge) }
    }

    var compactView: UIView? {
        get { Self.onScreen(lastCompact, among: compactViews) }
        set { Self.add(newValue, to: compactViews, last: &lastCompact) }
    }

    private static func onScreen(_ last: UIView?, among views: NSHashTable<UIView>) -> UIView? {
        if let last, last.window != nil { return last }
        return views.allObjects.first { $0.window != nil } ?? last
    }

    private static func add(_ view: UIView?, to views: NSHashTable<UIView>, last: inout UIView?) {
        guard let view else { return views.removeAllObjects() }
        views.add(view)
        last = view
    }
    weak var largeArtworkView: UIView?
    weak var compactArtworkView: UIView?

    func register(_ view: UIView, for role: Role) {
        switch role {
        case .large: largeView = view
        case .compact: compactView = view
        }
    }

    func unregister(_ view: UIView, for role: Role) {
        switch role {
        case .large:
            largeViews.remove(view)
            if lastLarge === view { lastLarge = nil }
        case .compact:
            compactViews.remove(view)
            if lastCompact === view { lastCompact = nil }
        }
    }

    func registerArtworkView(_ view: UIView, for role: Role) {
        switch role {
        case .large:
            largeArtworkView = view
        case .compact:
            compactArtworkView = view
            compactView = view
        }
    }

    /// Hides the real covers (UIKit-side, so it's immediate and never
    /// re-renders the player) while the presentation's flying cover stands in.
    private var hiddenArtworkViews: [UIView] = []

    func setArtworkViewsHidden(_ isHidden: Bool, keepsLarge: Bool = false) {
        // Restore exactly what was hidden: the pager may have registered a
        // different page since.
        hiddenArtworkViews.forEach { $0.alpha = 1 }
        hiddenArtworkViews = []
        guard isHidden else { return }
        hiddenArtworkViews = [keepsLarge ? nil : largeArtworkView, compactArtworkView].compactMap { $0 }
        hiddenArtworkViews.forEach { $0.alpha = 0 }
    }

    func frame(for role: Role, in container: UIView) -> CGRect? {
        let anchor = role == .large ? largeView : compactView
        guard let anchor, anchor.bounds.width > 1, anchor.bounds.height > 1 else { return nil }
        let frame = anchor.convert(anchor.bounds, to: container)
        return role == .compact ? MusicVideoPlayer.fitted(frame) : frame
    }
}

private struct NativeCompactPlayerArtwork: UIViewRepresentable {
    let artwork: ArtworkSource?
    let anchors: PlayerModeTransitionAnchors

    func makeUIView(context: Context) -> CompactPlayerArtworkView {
        let view = CompactPlayerArtworkView()
        view.configure(artwork: artwork)
        anchors.registerArtworkView(view, for: .compact)
        return view
    }

    func updateUIView(_ view: CompactPlayerArtworkView, context: Context) {
        view.configure(artwork: artwork)
        anchors.registerArtworkView(view, for: .compact)
    }
}

private final class CompactPlayerArtworkView: UIView {
    private let imageView = UIImageView()
    /// The music video, playing, when it stands in for the cover.
    private let videoHost = MusicVideoHostView(role: .compact)
    private var artwork: ArtworkSource?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.cornerRadius = 8
        isUserInteractionEnabled = false

        imageView.clipsToBounds = true
        imageView.tintColor = .secondaryLabel
        addSubview(imageView)
        NotificationCenter.default.addObserver(self, selector: #selector(videoStateDidChange), name: MusicVideoPlayer.stateDidChange, object: nil)
    }

    @objc private func videoStateDidChange() { updateVideo(animated: true) }

    private func updateVideo(animated: Bool) {
        let shows = MusicVideoPlayer.shared.isShown(for: artwork)
        if shows, videoHost.superview == nil {
            addSubview(videoHost)
            setNeedsLayout()
        } else if !shows, videoHost.superview != nil {
            videoHost.removeFromSuperview()
        }
        // The cover fades as it takes the video's shape (and back).
        let alpha: CGFloat = shows ? 0 : 1
        if imageView.alpha != alpha {
            if window != nil, animated {
                UIView.animate(withDuration: 0.35, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { self.imageView.alpha = alpha }
            } else {
                imageView.alpha = alpha
            }
        }
        if shows { backgroundColor = .clear }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:)")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        videoHost.frame = MusicVideoPlayer.fitted(bounds)
        videoHost.layer.cornerRadius = bounds.width > 100 ? 12 : 6
        layer.cornerRadius = bounds.width > 100 ? 12 : 8
    }

    func configure(artwork: ArtworkSource?) {
        // Another song's cover shows at once: swiped to, it lands where
        // the video was.
        let isNewSong = artwork != self.artwork
        self.artwork = artwork
        updateVideo(animated: !isNewSong)
        // A larger decode already in memory first: landed, the cover is
        // as tall as the video.
        if let image = artwork.flatMap({ ArtworkImageCache.shared.cachedImage(for: $0, points: 200) ?? ArtworkImageCache.shared.imageSync(for: $0, points: 56) }) {
            imageView.image = image
            imageView.contentMode = .scaleAspectFill
            backgroundColor = .clear
        } else {
            // Like the large cover's: the flight between them doesn't change it.
            imageView.image = NowPlayingCardController.placeholderCover
            imageView.contentMode = .scaleAspectFill
            backgroundColor = .clear
        }
    }
}

private struct NativePlayerTransitionAnchor: UIViewRepresentable {
    let role: PlayerModeTransitionAnchors.Role
    let anchors: PlayerModeTransitionAnchors

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        anchors.register(view, for: role)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        anchors.register(view, for: role)
    }

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        // Registration is refreshed whenever SwiftUI installs the replacement anchor.
    }
}

/// The short landscape player's cover flight: the cover moves between its
/// place and the small one beside the title with the portrait player's
/// spring. The source is measured before SwiftUI lays out the new state,
/// the target after.
private struct CoverFlightOverlay: UIViewRepresentable {
    let showsLyrics: Bool
    let artwork: ArtworkSource?
    /// The two places, measured.
    let anchors: PlayerModeTransitionAnchors
    /// The real covers, hidden while the copy flies.
    let covers: PlayerModeTransitionAnchors

    final class Coordinator {
        var showsLyrics: Bool?
        var animator: UIViewPropertyAnimator?
        weak var flying: SharedArtworkTransitionView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        context.coordinator.showsLyrics = showsLyrics
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        guard coordinator.showsLyrics != showsLyrics else { return }
        coordinator.showsLyrics = showsLyrics
        guard !UIAccessibility.isReduceMotionEnabled, view.window != nil else { return }

        let showsLyrics = showsLyrics
        let anchors = anchors
        let covers = covers
        let sourceRole: PlayerModeTransitionAnchors.Role = showsLyrics ? .large : .compact
        let targetRole: PlayerModeTransitionAnchors.Role = showsLyrics ? .compact : .large
        // Where it is now: a flight under way, or the anchor's old layout.
        let source = coordinator.flying?.layer.presentation()?.frame ?? anchors.frame(for: sourceRole, in: view)
        coordinator.animator?.stopAnimation(true)
        coordinator.flying?.removeFromSuperview()
        covers.setArtworkViewsHidden(false)
        guard let source, source.width > 1 else { return }

        let image = MusicVideoPlayer.coverImage(for: artwork, points: 400)
        let flying = SharedArtworkTransitionView(image: image ?? NowPlayingCardController.placeholderCover, isCompact: !showsLyrics, carriesVideo: MusicVideoPlayer.shared.isShown(for: artwork))
        flying.frame = source
        view.addSubview(flying)
        coordinator.flying = flying
        covers.setArtworkViewsHidden(true)

        // The new layout lands on the next run loop.
        DispatchQueue.main.async {
            guard coordinator.flying === flying else { return }
            view.superview?.layoutIfNeeded()
            covers.setArtworkViewsHidden(true)
            guard let target = anchors.frame(for: targetRole, in: view), target.width > 1 else {
                flying.removeFromSuperview()
                covers.setArtworkViewsHidden(false)
                return
            }
            let timing = UISpringTimingParameters(dampingRatio: 0.96, initialVelocity: CGVector(dx: 0, dy: showsLyrics ? 0.18 : -0.12))
            let animator = UIViewPropertyAnimator(duration: 0.62, timingParameters: timing)
            animator.addAnimations {
                flying.frame = target
                flying.applyCompactAppearance(showsLyrics)
            }
            animator.addCompletion { _ in
                guard coordinator.flying === flying else { return }
                covers.setArtworkViewsHidden(false)
                flying.removeFromSuperview()
                coordinator.animator = nil
            }
            coordinator.animator = animator
            animator.startAnimation()
        }
    }
}

private struct NativePlayerModeTransition<Cover: View, Lyrics: View>: UIViewControllerRepresentable {
    let showsLyrics: Bool
    let contentID: PlayerModeContentID
    let anchors: PlayerModeTransitionAnchors
    let artwork: ArtworkSource?
    let coverBottomInset: CGFloat
    let lyricsBottomInset: CGFloat
    let coverBuilder: () -> Cover
    let lyricsBuilder: () -> Lyrics

    init(
        showsLyrics: Bool,
        contentID: PlayerModeContentID,
        anchors: PlayerModeTransitionAnchors,
        artwork: ArtworkSource?,
        coverBottomInset: CGFloat = 0,
        lyricsBottomInset: CGFloat = 0,
        @ViewBuilder cover: @escaping () -> Cover,
        @ViewBuilder lyrics: @escaping () -> Lyrics
    ) {
        self.showsLyrics = showsLyrics
        self.contentID = contentID
        self.anchors = anchors
        self.artwork = artwork
        self.coverBottomInset = coverBottomInset
        self.lyricsBottomInset = lyricsBottomInset
        self.coverBuilder = cover
        self.lyricsBuilder = lyrics
    }

    func makeUIViewController(context: Context) -> NativePlayerModeTransitionController {
        NativePlayerModeTransitionController(
            cover: AnyView(coverBuilder()),
            lyrics: AnyView(lyricsBuilder()),
            contentID: contentID,
            anchors: anchors,
            artwork: artwork,
            showsLyrics: showsLyrics
        )
    }

    func updateUIViewController(_ controller: NativePlayerModeTransitionController, context: Context) {
        controller.updateContent(
            contentID: contentID,
            artwork: artwork,
            cover: { AnyView(self.coverBuilder()) },
            lyrics: { AnyView(self.lyricsBuilder()) }
        )
        controller.setBottomInsets(cover: coverBottomInset, lyrics: lyricsBottomInset)
        controller.setLyricsVisible(showsLyrics, animated: !UIAccessibility.isReduceMotionEnabled)
    }
}

@MainActor
private final class NativePlayerModeTransitionController: UIViewController {
    private struct ArtworkFrames {
        let large: CGRect
        let compact: CGRect

        func isApproximatelyEqual(to other: ArtworkFrames) -> Bool {
            large.isApproximatelyEqual(to: other.large)
                && compact.isApproximatelyEqual(to: other.compact)
        }
    }

    private let coverController: UIHostingController<AnyView>
    private let lyricsController: UIHostingController<AnyView>
    private let anchors: PlayerModeTransitionAnchors
    private var contentID: PlayerModeContentID
    private var artworkSource: ArtworkSource?
    private var artworkImage: UIImage? { MusicVideoPlayer.coverImage(for: artworkSource, points: 400) }
    private var displayedLyricsState: Bool?
    private var transitionAnimator: UIViewPropertyAnimator?
    private var transitionGeneration = 0
    private weak var transitionArtworkView: SharedArtworkTransitionView?
    private var coverBottom: NSLayoutConstraint?
    private var lyricsBottom: NSLayoutConstraint?

    init(
        cover: AnyView,
        lyrics: AnyView,
        contentID: PlayerModeContentID,
        anchors: PlayerModeTransitionAnchors,
        artwork: ArtworkSource?,
        showsLyrics: Bool
    ) {
        coverController = UIHostingController(rootView: cover)
        // The cover is laid out on the whole screen's width: a side inset
        // (the folded iPhone Duo's status bar) would push it off center.
        coverController.safeAreaRegions = []
        lyricsController = UIHostingController(rootView: lyrics)
        // The lyrics keep their room under a keyboard ("Correct Line…"'s
        // alert): making way for it shrank them, and they could stay so.
        lyricsController.safeAreaRegions = .container
        self.anchors = anchors
        self.contentID = contentID
        artworkSource = artwork
        displayedLyricsState = showsLyrics
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Built while the phone turns (each layout has its own), its pages'
        // default dark backgrounds faded out over the turn as a block.
        UIView.performWithoutAnimation { setUp() }
    }

    private func setUp() {
        view.backgroundColor = .clear

        coverBottom = install(coverController)
        veil.isUserInteractionEnabled = false
        veil.contentView.addSubview(veilDim)
        veilDim.backgroundColor = .black
        view.addSubview(veil)
        lyricsBottom = install(lyricsController)
        // Full-screen artwork's blur runs down behind the controls.
        coverController.view.clipsToBounds = !contentID.bleedsArtwork
        let showsLyrics = displayedLyricsState ?? false
        applyState(showsLyrics: showsLyrics)
        coverController.view.isUserInteractionEnabled = !showsLyrics
        lyricsController.view.isUserInteractionEnabled = showsLyrics
        finishState(showsLyrics: showsLyrics)
    }

    /// Full-screen artwork under the lyrics: the cover holds still and a
    /// dimmed blur rises over it, like a motion artwork's.
    private let veil = UIVisualEffectView(effect: nil)
    private let veilDim = UIView()
    /// Full-screen cover, no video: it stays put under the lyrics.
    private var holdsCover: Bool { contentID.bleedsArtwork && !contentID.hidesCover }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Reaches past the top and down behind the controls, like the cover.
        veil.frame = view.bounds.inset(by: UIEdgeInsets(top: -300, left: 0, bottom: -900, right: 0))
        veilDim.frame = veil.bounds
    }

    func updateContent(contentID: PlayerModeContentID, artwork: ArtworkSource?, cover: () -> AnyView, lyrics: () -> AnyView) {
        guard self.contentID != contentID else { return }
        let previous = self.contentID
        self.contentID = contentID
        artworkSource = artwork
        coverController.view.clipsToBounds = !contentID.bleedsArtwork
        // A video shown or hidden changes the ··· menu's rows (and, behind
        // the lyrics, the hidden cover's): rebuilding both pages right as
        // the video grows stalled its animation. They wait until it's done.
        var settled = contentID
        settled.musicVideoRevision = previous.musicVideoRevision
        let coverHidden = displayedLyricsState == true && !holdsCover && !previous.bleedsArtwork
        if coverHidden { settled.hidesCover = previous.hidesCover }
        if settled == previous {
            let cover = cover(), lyrics = lyrics()
            pendingContent?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.pendingContent = nil
                self?.coverController.rootView = cover
                self?.lyricsController.rootView = lyrics
            }
            pendingContent = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: work)
            return
        }
        pendingContent?.cancel()
        pendingContent = nil
        coverController.rootView = cover()
        lyricsController.rootView = lyrics()
    }

    private var pendingContent: DispatchWorkItem?

    func setLyricsVisible(_ showsLyrics: Bool, animated: Bool) {
        loadViewIfNeeded()
        guard displayedLyricsState != showsLyrics else { return }
        displayedLyricsState = showsLyrics
        // A rebuild put off (see `updateContent`) lands before the pages move.
        if let pending = pendingContent {
            pendingContent = nil
            pending.perform()
            pending.cancel()
        }

        if let transitionAnimator {
            transitionAnimator.stopAnimation(false)
            transitionAnimator.finishAnimation(at: .current)
        }
        transitionGeneration += 1
        let generation = transitionGeneration

        coverController.view.isHidden = false
        lyricsController.view.isHidden = false
        coverController.view.isUserInteractionEnabled = !showsLyrics
        lyricsController.view.isUserInteractionEnabled = showsLyrics
        view.layoutIfNeeded()
        coverController.view.layoutIfNeeded()
        lyricsController.view.layoutIfNeeded()

        guard animated else {
            applyState(showsLyrics: showsLyrics)
            finishState(showsLyrics: showsLyrics)
            return
        }

        DispatchQueue.main.async { [weak self] in
            self?.startLyricsTransition(
                showsLyrics: showsLyrics,
                generation: generation,
                layoutAttempt: 0,
                previousFrames: nil
            )
        }
    }

    private func startLyricsTransition(
        showsLyrics: Bool,
        generation: Int,
        layoutAttempt: Int,
        previousFrames: ArtworkFrames?
    ) {
        guard generation == transitionGeneration,
              displayedLyricsState == showsLyrics else { return }

        view.setNeedsLayout()
        coverController.view.setNeedsLayout()
        lyricsController.view.setNeedsLayout()
        view.layoutIfNeeded()
        coverController.view.layoutIfNeeded()
        lyricsController.view.layoutIfNeeded()

        // Full-screen, the cover holds still: nothing flies, so no frames to
        // wait for; the small cover fades with the lyrics it sits in.
        let frames = holdsCover ? nil : measuredArtworkFrames(for: showsLyrics)
        let framesAreStable = holdsCover || frames.map { currentFrames in
            previousFrames?.isApproximatelyEqual(to: currentFrames) ?? false
        } ?? false

        if !framesAreStable, layoutAttempt < 5 {
            DispatchQueue.main.async { [weak self] in
                self?.startLyricsTransition(
                    showsLyrics: showsLyrics,
                    generation: generation,
                    layoutAttempt: layoutAttempt + 1,
                    previousFrames: frames
                )
            }
            return
        }

        let artworkTransition = frames.flatMap {
            prepareArtworkTransition(showsLyrics: showsLyrics, frames: $0)
        }

        let timing = UISpringTimingParameters(
            dampingRatio: 0.96,
            initialVelocity: CGVector(dx: 0, dy: showsLyrics ? 0.18 : -0.12)
        )
        let animator = UIViewPropertyAnimator(duration: 0.62, timingParameters: timing)
        // The motion artwork stands in for the large cover: with nothing to
        // fly from, the small cover fades in and out in its own place.
        // Full-screen, the cover stays behind the lyrics the same way.
        let hidesLarge = contentID.hidesCover || contentID.bleedsArtwork
        if hidesLarge, let transition = artworkTransition, let compact = frames?.compact {
            transition.view.frame = compact
            transition.view.applyCompactAppearance(true)
            transition.view.alpha = showsLyrics ? 0 : 1
        }
        animator.addAnimations { [weak self] in
            self?.applyState(showsLyrics: showsLyrics)
            if hidesLarge {
                artworkTransition?.view.alpha = showsLyrics ? 1 : 0
            } else {
                artworkTransition?.view.frame = artworkTransition?.targetFrame ?? .zero
                artworkTransition?.view.applyCompactAppearance(showsLyrics)
            }
        }
        animator.addCompletion { [weak self] position in
            guard position == .end else { return }
            self?.finishState(showsLyrics: showsLyrics)
            artworkTransition?.view.removeFromSuperview()
            self?.transitionAnimator = nil
        }
        transitionAnimator = animator
        animator.startAnimation()
    }

    /// Room kept for the controls lying over the bottom: the cover's as
    /// when they're unfolded (it never moves), the lyrics' as they are.
    func setBottomInsets(cover: CGFloat, lyrics: CGFloat) {
        loadViewIfNeeded()
        var changed = false
        for (constraint, inset) in [(coverBottom, cover), (lyricsBottom, lyrics)] {
            guard let constraint, constraint.constant != -inset else { continue }
            constraint.constant = -inset
            changed = true
        }
        if changed { view.setNeedsLayout() }
    }

    /// Returns the child's bottom constraint.
    @discardableResult
    private func install(_ child: UIViewController) -> NSLayoutConstraint {
        addChild(child)
        child.view.backgroundColor = .clear
        child.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(child.view)
        let bottom = child.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            child.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            child.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            child.view.topAnchor.constraint(equalTo: view.topAnchor),
            bottom
        ])
        child.didMove(toParent: self)
        return bottom
    }

    private func applyState(showsLyrics: Bool) {
        let veiled = showsLyrics && holdsCover
        // Same blur, dim and ease as a motion artwork's under the lyrics.
        // The blur stays set and only fades: animating the effect itself
        // re-renders it each frame over the whole cover.
        if veil.effect == nil { veil.effect = UIBlurEffect(style: .systemUltraThinMaterialDark); veil.alpha = 0; veilDim.alpha = 0.3 }
        if veil.alpha != (veiled ? 1 : 0) {
            UIView.animate(withDuration: 0.4, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
                self.veil.alpha = veiled ? 1 : 0
            }
        }
        if holdsCover {
            coverController.view.transform = .identity
            coverController.view.alpha = 1
            lyricsController.view.transform = showsLyrics ? .identity : CGAffineTransform(translationX: 0, y: 104)
                .scaledBy(x: 0.985, y: 0.985)
            lyricsController.view.alpha = showsLyrics ? 1 : 0
        } else if showsLyrics {
            coverController.view.transform = CGAffineTransform(translationX: 0, y: -26)
                .scaledBy(x: 0.985, y: 0.985)
            coverController.view.alpha = 0
            lyricsController.view.transform = .identity
            lyricsController.view.alpha = 1
        } else {
            coverController.view.transform = .identity
            coverController.view.alpha = 1
            lyricsController.view.transform = CGAffineTransform(translationX: 0, y: 104)
                .scaledBy(x: 0.985, y: 0.985)
            lyricsController.view.alpha = 0
        }
    }

    private func finishState(showsLyrics: Bool) {
        coverController.view.isHidden = showsLyrics && !holdsCover
        lyricsController.view.isHidden = !showsLyrics
        coverController.view.accessibilityElementsHidden = showsLyrics
        lyricsController.view.accessibilityElementsHidden = !showsLyrics
        anchors.setArtworkViewsHidden(false)
        transitionArtworkView?.removeFromSuperview()
    }

    private func prepareArtworkTransition(
        showsLyrics: Bool,
        frames: ArtworkFrames
    ) -> (view: SharedArtworkTransitionView, targetFrame: CGRect)? {
        let sourceRole: PlayerModeTransitionAnchors.Role = showsLyrics ? .large : .compact
        let targetRole: PlayerModeTransitionAnchors.Role = showsLyrics ? .compact : .large
        let carriesVideo = MusicVideoPlayer.shared.isShown(for: artworkSource)
        // The video leaves from where it is seen, not the cover's anchor.
        let sourceFrame = sourceRole == .large
            ? (carriesVideo ? MusicVideoPlayer.shared.shownFrame(in: view) : nil) ?? frames.large
            : frames.compact
        let targetFrame = targetRole == .large ? frames.large : frames.compact

        transitionArtworkView?.removeFromSuperview()
        let artworkView = SharedArtworkTransitionView(
            // Without artwork, drawn like the covers it flies between.
            image: artworkImage ?? NowPlayingCardController.placeholderCover,
            isCompact: !showsLyrics,
            bleeds: contentID.bleedsArtwork,
            carriesVideo: carriesVideo
        )
        artworkView.frame = sourceFrame
        artworkView.isUserInteractionEnabled = false
        view.addSubview(artworkView)
        artworkView.layoutIfNeeded()
        transitionArtworkView = artworkView
        // Full-screen, the cover holds still behind the lyrics.
        anchors.setArtworkViewsHidden(true, keepsLarge: holdsCover)
        return (artworkView, targetFrame)
    }

    private func measuredArtworkFrames(for showsLyrics: Bool) -> ArtworkFrames? {
        let sourceRole: PlayerModeTransitionAnchors.Role = showsLyrics ? .large : .compact
        let targetRole: PlayerModeTransitionAnchors.Role = showsLyrics ? .compact : .large
        guard let sourceFrame = convertedArtworkFrame(for: sourceRole) else { return nil }

        let coverTransform = coverController.view.transform
        let coverAlpha = coverController.view.alpha
        let lyricsTransform = lyricsController.view.transform
        let lyricsAlpha = lyricsController.view.alpha

        var targetFrame: CGRect?
        UIView.performWithoutAnimation {
            applyState(showsLyrics: showsLyrics)
            view.layoutIfNeeded()
            coverController.view.layoutIfNeeded()
            lyricsController.view.layoutIfNeeded()
            targetFrame = convertedArtworkFrame(for: targetRole)

            coverController.view.transform = coverTransform
            coverController.view.alpha = coverAlpha
            lyricsController.view.transform = lyricsTransform
            lyricsController.view.alpha = lyricsAlpha
        }

        guard let targetFrame else { return nil }
        let large = sourceRole == .large ? sourceFrame : targetFrame
        let compact = sourceRole == .compact ? sourceFrame : targetFrame
        guard
              isValidArtworkFrames(large: large, compact: compact) else { return nil }
        return ArtworkFrames(large: large, compact: compact)
    }

    private func isValidArtworkFrames(large: CGRect, compact: CGRect) -> Bool {
        guard !large.isNull, !compact.isNull,
              large.origin.x.isFinite, large.origin.y.isFinite,
              large.width.isFinite, large.height.isFinite,
              compact.origin.x.isFinite, compact.origin.y.isFinite,
              compact.width.isFinite, compact.height.isFinite,
              (180...560).contains(large.width),
              (100...560).contains(large.height) else { return false }
        if MusicVideoPlayer.shared.shownSongID != nil, compact.width > 100 {
            // The music video moves up above the lyrics, its size kept.
            guard (100...600).contains(compact.width), (56...400).contains(compact.height) else { return false }
        } else {
            guard (44...64).contains(compact.width),
                  (20...64).contains(compact.height),
                  large.width > compact.width * 3,
                  large.height > compact.height * 2 else { return false }
        }

        let visibleBounds = view.bounds.insetBy(dx: -24, dy: -24)
        return visibleBounds.intersects(large) && visibleBounds.intersects(compact)
    }

    private func convertedArtworkFrame(for role: PlayerModeTransitionAnchors.Role) -> CGRect? {
        let anchorView: UIView?
        switch role {
        case .large:
            anchorView = anchors.largeView
        case .compact:
            anchorView = anchors.compactView
        }

        guard let anchorView,
              anchorView.bounds.width > 1,
              anchorView.bounds.height > 1 else { return nil }
        let frame = anchorView.convert(anchorView.bounds, to: view)
        return role == .compact ? MusicVideoPlayer.fitted(frame) : frame
    }
}

private extension CGRect {
    func isApproximatelyEqual(to other: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(minX - other.minX) <= tolerance
            && abs(minY - other.minY) <= tolerance
            && abs(width - other.width) <= tolerance
            && abs(height - other.height) <= tolerance
    }
}

private final class SharedArtworkTransitionView: UIView {
    private let imageView = UIImageView()
    private let fadeMask = ArtworkFadeMaskView()
    /// The large cover is the full-screen artwork.
    private let bleeds: Bool

    /// The playing music video, carried along in the flight.
    private let videoHost: MusicVideoHostView?

    init(image: UIImage, isCompact: Bool, bleeds: Bool = false, carriesVideo: Bool = false) {
        self.bleeds = bleeds
        videoHost = carriesVideo ? MusicVideoHostView(role: .flight) : nil
        super.init(frame: .zero)
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor

        imageView.image = image
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerCurve = .continuous
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(imageView)
        if let videoHost {
            // The video alone flies (its own still under it while it loads).
            imageView.isHidden = true
            videoHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            // Held by its corner, which never moves: held by its center, the
            // video jumped aside by half the size it was about to gain or
            // lose (paused, it is smaller on the cover page).
            videoHost.layer.anchorPoint = .zero
            addSubview(videoHost)
        }
        if bleeds { imageView.mask = fadeMask }

        applyCompactAppearance(isCompact)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:)")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        videoHost?.frame = bounds
        fadeMask.frame = bounds
        // Placed (not flying): the shadow's shape at once.
        if let radius = shadowCornerRadius, UIView.inheritedAnimationDuration == 0, layer.animation(forKey: "shadowPath") == nil {
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
        }
    }

    /// The shadow's shape is given (a rounded box): drawn from the
    /// content's own shape, it took an extra pass every frame of the
    /// flight. The video is drawn over this view, not in it, and needs it;
    /// the full-screen artwork, which melts away at its foot, keeps its own.
    private var shadowCornerRadius: CGFloat? {
        if let videoHost { return videoHost.layer.cornerRadius }
        return bleeds ? nil : imageView.layer.cornerRadius
    }

    /// Called in the flight's animation, right after the new frame.
    func applyCompactAppearance(_ isCompact: Bool) {
        // The music video above the lyrics is as large as on the cover page.
        let isCompact = isCompact && bounds.width < 100
        imageView.layer.cornerRadius = isCompact ? 8 : (bleeds ? 0 : 16)
        videoHost?.layer.cornerRadius = isCompact ? 6 : 12
        fadeMask.frame = bounds
        fadeMask.fades = bleeds && !isCompact
        // The shadow's shape, moved with the flight's spring.
        if let radius = shadowCornerRadius {
            let path = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
            if UIView.inheritedAnimationDuration > 0, let old = layer.presentation()?.shadowPath ?? layer.shadowPath {
                let spring = CASpringAnimation(perceptualDuration: 0.62, bounce: 0.04)
                spring.keyPath = "shadowPath"
                spring.fromValue = old
                spring.toValue = path
                layer.add(spring, forKey: "shadowPath")
            }
            layer.shadowPath = path
        } else {
            layer.removeAnimation(forKey: "shadowPath")
            layer.shadowPath = nil
        }
        if let videoHost {
            // The video follows the frame within the same animation.
            layoutIfNeeded()
            videoHost.layoutIfNeeded()
        }
        layer.shadowOpacity = isCompact ? 0.26 : (bleeds ? 0 : 0.32)
        layer.shadowRadius = isCompact ? 12 : 28
        layer.shadowOffset = CGSize(width: 0, height: isCompact ? 7 : 18)
    }
}

private struct PlayerSeekSection: View {
    @StateObject private var progress: PlayerSeekProgress
    @Binding private var scrubbingTime: TimeInterval?
    let onSeek: (TimeInterval) -> Void

    init(
        playerService: MusicPlayerService,
        scrubbingTime: Binding<TimeInterval?>,
        onSeek: @escaping (TimeInterval) -> Void
    ) {
        _progress = StateObject(wrappedValue: PlayerSeekProgress(playerService: playerService))
        _scrubbingTime = scrubbingTime
        self.onSeek = onSeek
    }

    var body: some View {
        let displayTime = clamped(scrubbingTime ?? progress.currentTime)

        VStack(spacing: 4) {
            LiquidGlassSeekSlider(
                value: displayTime,
                duration: progress.duration,
                onSeek: { newValue in
                    scrubbingTime = nil
                    onSeek(newValue)
                },
                onScrub: { time in
                    scrubbingTime = time
                },
                onCancel: {
                    scrubbingTime = nil
                }
            )
            .frame(height: 30)
            .overlay {
                // Only while mixing: its blend mode turned the player's
                // fades (turning the phone) into dark blocks.
                if progress.mixGlow != .none { MixGlowView(glow: progress.mixGlow) }
            }

            HStack {
                Text(formattedTime(displayTime))
                Spacer()
                Text(formattedTime(max(progress.duration - displayTime, 0), remaining: true))
            }
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }

    private func clamped(_ time: TimeInterval) -> TimeInterval {
        guard progress.duration > 0 else { return 0 }
        return max(0, min(time, progress.duration))
    }

    private func formattedTime(_ time: TimeInterval, remaining: Bool = false) -> String {
        let safeTime = max(0, time)
        let minutes = Int(safeTime) / 60
        let seconds = Int(safeTime) % 60
        return String(format: remaining ? "-%d:%02d" : "%d:%02d", minutes, seconds)
    }
}


/// Like Music's: while songs mix, the end of the bar the music is going
/// out of (then, once the next song is in, its start) softly glows.
private struct MixGlowView: View {
    let glow: MixGlow
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 0) {
            spot.opacity(glow == .incoming ? 1 : 0)
            Spacer(minLength: 0)
            spot.opacity(glow == .outgoing ? 1 : 0)
        }
        .allowsHitTesting(false)
        .animation(.smooth(duration: 0.8), value: glow)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { pulse = true }
        }
    }

    private var spot: some View {
        Capsule()
            .fill(.white)
            .frame(width: 44, height: 7)
            .blur(radius: 7)
            .opacity(pulse ? 0.75 : 0.35)
            .blendMode(.plusLighter)
    }
}

@MainActor
private final class PlayerSeekProgress: ObservableObject {
    @Published private(set) var currentTime: TimeInterval
    @Published private(set) var duration: TimeInterval
    @Published private(set) var mixGlow: MixGlow

    private var cancellables = Set<AnyCancellable>()

    init(playerService: MusicPlayerService) {
        currentTime = playerService.currentTime
        duration = playerService.duration
        mixGlow = playerService.mixGlow

        playerService.$mixGlow
            .removeDuplicates()
            .assign(to: &$mixGlow)

        // Only while the player is on screen: closed (or the phone locked on
        // it), its bar was still redrawn four times a second. Shown again,
        // it starts from the current time at once.
        let visibility = NowPlayingVisibility.shared
        visibility.$isVisible
            .combineLatest(visibility.$isAppShown) { $0 && $1 }
            .removeDuplicates()
            .map { visible -> AnyPublisher<TimeInterval, Never> in
                visible ? playerService.$currentTime.eraseToAnyPublisher() : Empty().eraseToAnyPublisher()
            }
            .switchToLatest()
            // Only when what it shows changes: the times are whole seconds,
            // and the bar moves by a second at least (see the slider).
            .removeDuplicates { [weak playerService] old, new in
                let duration = playerService?.duration ?? 0
                func shown(_ time: TimeInterval) -> (Int, Int) {
                    let time = max(0, min(time, duration))
                    return (Int(time), Int(duration - time))
                }
                return shown(old) == shown(new)
            }
            .assign(to: &$currentTime)

        playerService.$duration
            .removeDuplicates()
            .assign(to: &$duration)
    }
}

struct PlayerIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1.0)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

struct PlaybackControlButton: View {
    let icon: String
    let fontSize: CGFloat
    let frameSize: CGFloat
    let action: () -> Void
    var longPressAction: (() -> Void)? = nil

    @State private var isPressed = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: fontSize, weight: .semibold))
            .frame(width: frameSize, height: frameSize)
            .scaleEffect(isPressed ? 0.86 : 1.0)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: isPressed)
            .contentShape(Rectangle())
            .onTapGesture { action() }
            .onLongPressGesture(minimumDuration: 0.5, pressing: { pressing in
                isPressed = pressing
                if pressing {
                    startRepeating()
                } else {
                    stopRepeating()
                }
            }, perform: {})
            .onDisappear { stopRepeating() }
            .accessibilityLabel(icon.hasPrefix("backward") ? "Previous" : "Next")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }

    /// Holding the button skips through the song (after the long-press delay).
    private func startRepeating() {
        guard let longPressAction else { return }
        repeatTask?.cancel()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            while !Task.isCancelled {
                longPressAction()
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }

    private func stopRepeating() {
        repeatTask?.cancel()
        repeatTask = nil
    }
}

struct AirPlayRoutePicker: UIViewRepresentable {
    var tint: UIColor = .white

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = tint
        picker.activeTintColor = tint == .white ? .white : .tintColor
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct LiquidGlassSeekSlider: UIViewRepresentable {
    let value: TimeInterval
    let duration: TimeInterval
    let onSeek: (TimeInterval) -> Void
    var onScrub: ((TimeInterval) -> Void)?
    var onCancel: (() -> Void)?

    func makeUIView(context: Context) -> MediaPlaybackSlider {
        let slider = MediaPlaybackSlider()
        slider.minimumValue = 0
        slider.isContinuous = true
        slider.accessibilityLabel = String(localized: "Position")
        slider.onCommit = { [coordinator = context.coordinator] value in
            coordinator.commit(value)
        }
        configure(slider)
        return slider
    }

    func updateUIView(_ slider: MediaPlaybackSlider, context: Context) {
        context.coordinator.parent = self
        slider.onCommit = { [coordinator = context.coordinator] value in
            coordinator.commit(value)
        }
        slider.onChanged = { [coordinator = context.coordinator] value in
            coordinator.scrub(value)
        }
        slider.onCancel = { [coordinator = context.coordinator] in
            coordinator.parent.onCancel?()
        }
        // Colors and style are set once (dynamic colors follow the
        // appearance): setting the thumb's tint each tick redrew it.
        let maximum = Float(max(duration, 1))
        if slider.maximumValue != maximum { slider.maximumValue = maximum }
        if slider.isEnabled != (duration > 0) { slider.isEnabled = duration > 0 }

        guard !slider.isScrubbing else { return }

        let clampedValue = Float(clamped(value))
        let secondDelta = abs(slider.value - clampedValue)
        guard secondDelta >= 0.8 else {
            if slider.value == 0, clampedValue > 0 {
                slider.setValue(clampedValue, animated: false)
            }
            return
        }
        slider.setValue(clampedValue, animated: false)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    private func configure(_ slider: MediaPlaybackSlider) {
        // The Mac's own slider can't be recolored (UIKit throws): the
        // touch one, drawn the same everywhere.
        if MacApp.isActive { slider.preferredBehavioralStyle = .pad }
        slider.minimumTrackTintColor = UIColor.label.withAlphaComponent(0.92)
        slider.maximumTrackTintColor = UIColor.label.withAlphaComponent(0.24)
        slider.thumbTintColor = UIColor.label.withAlphaComponent(0.92)

        if #available(iOS 26.0, *) {
            slider.sliderStyle = .thumbless
        }
    }

    private func clamped(_ time: TimeInterval) -> TimeInterval {
        guard duration > 0 else { return 0 }
        return max(0, min(time, duration))
    }

    final class Coordinator: NSObject {
        var parent: LiquidGlassSeekSlider

        init(parent: LiquidGlassSeekSlider) {
            self.parent = parent
        }

        @MainActor func commit(_ value: Float) {
            parent.onSeek(TimeInterval(value))
        }

        @MainActor func scrub(_ value: Float) {
            parent.onScrub?(TimeInterval(value))
        }
    }
}

    final class MediaPlaybackSlider: UISlider {
    var onCommit: ((Float) -> Void)?
    var onChanged: ((Float) -> Void)?
    var onCancel: (() -> Void)?
    private(set) var isScrubbing = false
    private var trackingStartX: CGFloat = 0
    private var trackingStartValue: Float = 0

    /// Laid out at a new width, at once: built while the phone turns, its
    /// track grew from nothing, from the system's blue to white.
    private var laidOutWidth: CGFloat = 0

    override func layoutSubviews() {
        guard bounds.width != laidOutWidth else { return super.layoutSubviews() }
        laidOutWidth = bounds.width
        UIView.performWithoutAnimation { super.layoutSubviews() }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: 0, dy: -12).contains(point)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        isScrubbing = true
        trackingStartX = touch.location(in: self).x
        trackingStartValue = value
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        updateValue(relativeTo: touch)
        onChanged?(value)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch {
            updateValue(relativeTo: touch)
        }
        isScrubbing = false
        onCommit?(value)
    }

    override func cancelTracking(with event: UIEvent?) {
        isScrubbing = false
        onCancel?()
    }

    private func updateValue(relativeTo touch: UITouch) {
        let track = trackRect(forBounds: bounds)
        guard track.width > 0 else { return }

        let locationX = touch.location(in: self).x
        let delta = Float((locationX - trackingStartX) / track.width)
        let range = maximumValue - minimumValue
        let updatedValue = trackingStartValue + delta * range
        setValue(min(max(updatedValue, minimumValue), maximumValue), animated: false)
    }
}


struct FullscreenCoverPager: UIViewControllerRepresentable {
    let previousSong: Song?
    let currentSong: Song?
    let nextSong: Song?
    let artworkSize: CGFloat
    let artworkScale: CGFloat
    let allowsPaging: Bool
    let resetID: Int
    /// Full-screen artwork: square corners, no shadow, melting at the bottom.
    var bleeds = false
    /// How far below the top the full-screen artwork sits.
    var bleedLift: CGFloat = 0
    /// Sideways beside a video: the next and previous covers drawn this
    /// large (before the scale), this far aside (on screen), as they'll be
    /// once theirs.
    var neighbourArtworkSize: CGFloat?
    var neighbourShift: CGFloat = 0
    /// Sideways: the region the pages are cut to, which the video keeps to
    /// as well.
    var videoClip: MusicVideoClip?
    let transitionAnchors: PlayerModeTransitionAnchors
    let onPrevious: () -> Void
    let onNext: () -> Void

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.configure(
            previousSong: previousSong,
            currentSong: currentSong,
            nextSong: nextSong,
            artworkSize: artworkSize,
            neighbourArtworkSize: neighbourArtworkSize ?? artworkSize,
            neighbourShift: neighbourShift,
            artworkScale: artworkScale,
            allowsPaging: allowsPaging,
            resetID: resetID,
            bleeds: bleeds,
            bleedLift: bleedLift,
            transitionAnchors: transitionAnchors,
            onPrevious: onPrevious,
            onNext: onNext
        )
        controller.pagerView.videoClip = videoClip
    }

    /// The pages' view: the video on the current one finds its region here.
    final class PagerView: UIView, MusicVideoClipping {
        var videoClip: MusicVideoClip?
    }

    final class Controller: UIViewController, UIScrollViewDelegate {
        private enum PageKind {
            case previous
            case current
            case next
        }

        private let scrollView = UIScrollView()
        private var neighbours: (previous: Song?, next: Song?)
        private let stackView = UIStackView()
        private var pageControllers: [UIHostingController<AnyView>] = []
        private var pageKinds: [PageKind] = []
        private var currentPageIndex = 0
        private var pageSignature = ""
        private var onPrevious: (() -> Void)?
        private var onNext: (() -> Void)?
        private var currentSongID: UUID?
        /// When a swipe last changed the song: those already slid into place.
        private var swipedAt = Date.distantPast
        private var didLayoutInitialOffset = false
        private var lastLayoutWidth: CGFloat = 0
        private var isRecentering = false
        private var renderedArtworkSize: CGFloat = 0
        private var renderedNeighbourSize: CGFloat = 0
        private var renderedNeighbourShift: CGFloat = 0
        private var renderedArtworkScale: CGFloat = 1
        /// The scale the current page is shown at, for its menu's preview.
        private let shownScale = ShownArtworkScale()
        private var renderedBleeds = false
        private var renderedLift: CGFloat = 0
        private var didApplyInitialArtworkScale = false
        private var lastResetID = 0

        let pagerView = PagerView()

        override func loadView() {
            view = pagerView
        }

        override func viewDidLoad() {
            super.viewDidLoad()

            view.backgroundColor = .clear
            view.clipsToBounds = false
            scrollView.backgroundColor = .clear
            scrollView.clipsToBounds = false
            scrollView.delegate = self
            scrollView.isPagingEnabled = true
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
            scrollView.alwaysBounceHorizontal = true
            scrollView.alwaysBounceVertical = false
            scrollView.decelerationRate = .fast
            scrollView.contentInsetAdjustmentBehavior = .never
            scrollView.translatesAutoresizingMaskIntoConstraints = false

            stackView.axis = .horizontal
            stackView.alignment = .fill
            stackView.distribution = .fill
            stackView.spacing = 0
            stackView.clipsToBounds = false
            stackView.translatesAutoresizingMaskIntoConstraints = false

            view.addSubview(scrollView)
            scrollView.addSubview(stackView)

            NSLayoutConstraint.activate([
                scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                scrollView.topAnchor.constraint(equalTo: view.topAnchor),
                scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

                stackView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
                stackView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
                stackView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
                stackView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
                stackView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
            ])

            ensurePageControllerCount(1)
            applyNeighbourVisibility()
            neighboursObserver = NotificationCenter.default.addObserver(forName: Self.neighboursNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyNeighbourVisibility() }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if Self.hidesPages { applyNeighbourVisibility() }
            let width = scrollView.bounds.width
            guard width > 0 else { return }
            // Also when the width changes (an iPhone Duo folded or unfolded
            // with the player open): pages are a width apart.
            guard !didLayoutInitialOffset || (abs(width - lastLayoutWidth) > 0.5 && !scrollView.isDragging && !scrollView.isDecelerating) else { return }
            didLayoutInitialOffset = true
            lastLayoutWidth = width
            scrollView.layoutIfNeeded()
            recenter(animated: false)
        }

        /// True while the screen turns: the offset lags the resizing pages,
        /// so the neighbouring covers would peek in. The presentation's
        /// flying cover stands in for the current one.
        static var hidesPages = false {
            didSet { NotificationCenter.default.post(name: neighboursNotification, object: nil) }
        }
        static let neighboursNotification = Notification.Name("FullscreenCoverPager.neighbours")

        private var neighboursObserver: NSObjectProtocol?

        fileprivate func applyNeighbourVisibility() {
            // The whole strip, so pages added during the turn are hidden too.
            scrollView.alpha = Self.hidesPages ? 0 : 1
        }

        func configure(
            previousSong: Song?,
            currentSong: Song?,
            nextSong: Song?,
            artworkSize: CGFloat,
            neighbourArtworkSize: CGFloat,
            neighbourShift: CGFloat,
            artworkScale: CGFloat,
            allowsPaging: Bool,
            resetID: Int,
            bleeds: Bool,
            bleedLift: CGFloat,
            transitionAnchors: PlayerModeTransitionAnchors,
            onPrevious: @escaping () -> Void,
            onNext: @escaping () -> Void
        ) {
            self.onPrevious = onPrevious
            self.onNext = onNext
            // Decode the neighbours' covers ahead of a swipe.
            neighbours = (previousSong, nextSong)
            for song in [previousSong, nextSong].compactMap({ $0 }) {
                let source = song.artworkSource
                Task.detached(priority: .utility) { _ = await ArtworkImageCache.shared.image(for: source, points: neighbourArtworkSize) }
            }

            let pages = makePages(previousSong: previousSong, currentSong: currentSong, nextSong: nextSong)
            let nextPageSignature = signature(for: pages)
            let pageCountChanged = pageControllers.count != pages.count
            let pageSignatureChanged = pageSignature != nextPageSignature
            let artworkSizeChanged = abs(renderedArtworkSize - artworkSize) > 0.5
            let neighbourSizeChanged = abs(renderedNeighbourSize - neighbourArtworkSize) > 0.5
            let neighbourShiftChanged = abs(renderedNeighbourShift - neighbourShift) > 0.5
            let artworkScaleChanged = abs(renderedArtworkScale - artworkScale) > 0.001
            let songChanged = currentSongID != currentSong?.id

            let sizeChanged = artworkSizeChanged || artworkScaleChanged
            let needsRebuild = pageCountChanged || pageSignatureChanged || artworkSizeChanged || neighbourSizeChanged || renderedBleeds != bleeds || abs(renderedLift - bleedLift) > 0.5
            let resetChanged = lastResetID != resetID

            // Always align the page count before touching pageControllers by index,
            // otherwise a 1 -> 3 transition (initial open) crashes with index-out-of-range.
            if pageCountChanged {
                ensurePageControllerCount(pages.count)
            }
            pageKinds = pages.map(\.kind)
            currentPageIndex = pages.firstIndex { $0.kind == .current } ?? 0
            // Full-screen, the page registers its sharp artwork itself: the
            // blur around it stays while a copy flies in its place.
            if !bleeds {
                transitionAnchors.registerArtworkView(pageControllers[currentPageIndex].view, for: .large)
            }

            // Full-screen, a song changed by the buttons (or ending) fades
            // over: a cut showed the new cover before its colors below.
            // Mixing, the covers cross-fade as slowly as the songs do.
            let mixing = MusicPlayerService.shared.mixGlow != .none
            if bleeds == renderedBleeds, bleeds || mixing, currentSongID != nil, currentSongID != currentSong?.id,
               Date().timeIntervalSince(swipedAt) > 0.6, view.window != nil,
               case let area = CGRect(x: 0, y: -bleedLift, width: view.bounds.width, height: bleedLift + view.bounds.height * 2.1),
               let still = view.resizableSnapshotView(from: area, afterScreenUpdates: false, withCapInsets: .zero) {
                // The blur reaches above and below the pager: all of it fades.
                still.frame = area
                still.isUserInteractionEnabled = false
                view.addSubview(still)
                UIView.animate(withDuration: mixing ? 1.4 : 0.4, delay: 0.05, options: [.curveEaseInOut, .allowUserInteraction]) {
                    still.alpha = 0
                } completion: { _ in
                    still.removeFromSuperview()
                }
            }

            if needsRebuild {
                for (index, page) in pages.enumerated() {
                    pageControllers[index].rootView = AnyView(
                        FullscreenCoverPage(
                            song: page.song,
                            artworkSize: page.kind == .current ? artworkSize : neighbourArtworkSize,
                            bleeds: bleeds,
                            lift: bleedLift,
                            opensLeading: index == 0,
                            opensTrailing: index == pages.count - 1,
                            anchors: page.kind == .current ? transitionAnchors : nil,
                            shownScale: shownScale
                        )
                    )
                }
                renderedLift = bleedLift
                renderedArtworkSize = artworkSize
                renderedNeighbourSize = neighbourArtworkSize
                renderedBleeds = bleeds
            }

            if sizeChanged || neighbourShiftChanged || needsRebuild {
                renderedNeighbourShift = neighbourShift
                // A song drawn at another size (a video's, sideways) is
                // already in place: the page swiped in was drawn as this.
                applyArtworkScale(artworkScale, animated: artworkScaleChanged && !(songChanged && artworkSizeChanged))
            }

            scrollView.isScrollEnabled = allowsPaging && pages.count > 1

            if currentSongID != currentSong?.id || pageSignatureChanged {
                currentSongID = currentSong?.id
                pageSignature = nextPageSignature
                recenter(animated: false)
            }

            if resetChanged {
                lastResetID = resetID
                recenter(animated: false)
            }
        }

        private func applyArtworkScale(_ scale: CGFloat, animated: Bool) {
            let transform = CGAffineTransform(scaleX: scale, y: scale)
            // Scaled, then moved: the shift is on screen.
            let aside = CGAffineTransform(translationX: renderedNeighbourShift, y: 0).scaledBy(x: scale, y: scale)
            let shouldAnimate = animated && didApplyInitialArtworkScale && view.window != nil
            let changes = { [pageControllers, pageKinds] in
                for (index, controller) in pageControllers.enumerated() {
                    controller.view.transform = pageKinds[safe: index] == .current ? transform : aside
                }
            }

            if shouldAnimate {
                // Apple Music's cover "breathes" in and out with a soft spring.
                var breath: UUID?
                UIView.animate(
                    springDuration: 0.55,
                    bounce: 0.22,
                    initialSpringVelocity: 0,
                    delay: 0,
                    options: [.allowUserInteraction, .beginFromCurrentState],
                    animations: {
                        changes()
                        breath = MusicVideoPlayer.shared.breatheAlong()
                    },
                    completion: { _ in
                        if let breath { MusicVideoPlayer.shared.endBreath(breath) }
                    }
                )
            } else {
                changes()
                didApplyInitialArtworkScale = true
            }

            renderedArtworkScale = scale
            shownScale.value = scale
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isRecentering = false
            MusicVideoPlayer.shared.endBreath()
        }


        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard scrollView.isDragging, scrollView.bounds.width > 0 else { return }
            let moved = scrollView.contentOffset.x - scrollView.bounds.width * CGFloat(currentPageIndex)
            guard abs(moved) > 4 else { return }
            MusicVideoPlayer.shared.prepareCarry(for: moved > 0 ? neighbours.next : neighbours.previous)
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                finishScroll()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishScroll()
        }

        private func finishScroll() {
            guard !isRecentering, scrollView.bounds.width > 0 else { return }

            let rawPage = Int(round(scrollView.contentOffset.x / scrollView.bounds.width))
            let page = min(max(rawPage, 0), max(pageKinds.count - 1, 0))
            switch pageKinds[safe: page] {
            case .previous:
                swipedAt = Date()
                MusicVideoPlayer.shared.noteSwipe()
                onPrevious?()
                return
            case .next:
                swipedAt = Date()
                MusicVideoPlayer.shared.noteSwipe()
                onNext?()
                return
            default:
                break
            }

            recenter(animated: page == currentPageIndex)
        }

        private func recenter(animated: Bool) {
            guard scrollView.bounds.width > 0 else { return }
            isRecentering = true
            scrollView.setContentOffset(CGPoint(x: scrollView.bounds.width * CGFloat(currentPageIndex), y: 0), animated: animated)
            if !animated {
                isRecentering = false
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    self?.isRecentering = false
                }
            }
        }

        private func makePages(previousSong: Song?, currentSong: Song?, nextSong: Song?) -> [(kind: PageKind, song: Song?)] {
            var pages: [(kind: PageKind, song: Song?)] = []
            if let previousSong {
                pages.append((.previous, previousSong))
            }
            pages.append((.current, currentSong))
            if let nextSong {
                pages.append((.next, nextSong))
            }
            return pages
        }

        private func signature(for pages: [(kind: PageKind, song: Song?)]) -> String {
            pages
                .map { "\($0.kind)-\($0.song?.id.uuidString ?? "nil")" }
                .joined(separator: "|")
        }

        private func ensurePageControllerCount(_ count: Int) {
            // Built inside an animation (a turn), a page faded its default
            // dark background out and grew into its scale.
            UIView.performWithoutAnimation { addPageControllers(upTo: count) }
        }

        private func addPageControllers(upTo count: Int) {
            while pageControllers.count < count {
                let controller = UIHostingController(rootView: AnyView(FullscreenCoverPage(song: nil, artworkSize: 240)))
                // Centered on the page, not on its safe area (see the cover
                // controller).
                controller.safeAreaRegions = []
                addChild(controller)
                controller.view.backgroundColor = .clear
                controller.view.clipsToBounds = false
                controller.view.transform = CGAffineTransform(scaleX: renderedArtworkScale, y: renderedArtworkScale)
                controller.view.translatesAutoresizingMaskIntoConstraints = false
                stackView.addArrangedSubview(controller.view)
                NSLayoutConstraint.activate([
                    controller.view.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
                    controller.view.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
                ])
                controller.didMove(toParent: self)
                pageControllers.append(controller)
            }

            while pageControllers.count > count, let controller = pageControllers.last {
                controller.willMove(toParent: nil)
                stackView.removeArrangedSubview(controller.view)
                controller.view.removeFromSuperview()
                controller.removeFromParent()
                pageControllers.removeLast()
            }
        }
    }
}

struct FullscreenCoverPage: View {
    let song: Song?
    let artworkSize: CGFloat
    var bleeds = false
    var lift: CGFloat = 0
    /// The first or last page: its blur carries on into the void the
    /// rubber band shows.
    var opensLeading = false
    var opensTrailing = false
    /// The current page's: its sharp artwork hides while a copy flies.
    var anchors: PlayerModeTransitionAnchors?
    /// The page's scale on screen: drawn at its largest, it's shrunk
    /// sideways and on the iPad (and for a pause).
    var shownScale: ShownArtworkScale?
    @ObservedObject private var musicVideo = MusicVideoPlayer.shared

    /// The song's music video stands in for the cover: the square flattens
    /// to the video's shape, centered, as wide as before.
    private var showsVideo: Bool {
        anchors != nil && musicVideo.holdsPlace(of: song?.id)
    }

    /// Beside a video that hands over to this song's: its card, as it will
    /// be there.
    private var previewsCard: Bool {
        guard anchors == nil, !bleeds, let song, musicVideo.shownSongID != nil else { return false }
        return musicVideo.carries(into: song)
    }
    private var isVideoShaped: Bool { showsVideo || previewsCard }
    /// The video's size, or a neighbour's own: it lands as it will stay.
    private var videoSize: CGSize {
        MusicVideoPlayer.videoSize(side: artworkSize, aspect: previewsCard ? song.map(musicVideo.carriedShape(for:)) : nil)
    }

    var body: some View {
        ZStack {
            if bleeds {
                // Square at the top of the page: the page reaches further
                // down so the area under the cover swipes too.
                bleedingArtwork
                    .frame(width: artworkSize, height: artworkSize)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                ZStack {
                    artwork
                        .frame(width: artworkSize, height: artworkSize)
                        .opacity(isVideoShaped ? 0 : 1)
                    if previewsCard, let song {
                        MusicVideoCarryPreview(song: song, size: videoSize)
                            .transition(.identity)
                    }
                    if showsVideo, let still = musicVideo.carryStill {
                        // Just swiped to: the video's place, made anew,
                        // has no size on its first frame.
                        Image(uiImage: still)
                            .resizable()
                            .frame(width: MusicVideoPlayer.videoSize(side: artworkSize).width, height: MusicVideoPlayer.videoSize(side: artworkSize).height)
                            .transition(.identity)
                    }
                    if showsVideo {
                        // The corners the cover page clips to: the video,
                        // over it, rounds its own.
                        MusicVideoHost(role: .large, cornerRadius: 12)
                            .frame(width: MusicVideoPlayer.videoSize(side: artworkSize).width, height: MusicVideoPlayer.videoSize(side: artworkSize).height)
                            // There at once: the video over it fades in itself.
                            .transition(.identity)
                    }
                }
                .frame(width: isVideoShaped ? videoSize.width : artworkSize,
                       height: isVideoShaped ? videoSize.height : artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                // A tap: the song's music video, or back to the cover.
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture {
                    guard anchors != nil, let song, MusicVideoFeature.isAvailable else { return }
                    MusicVideoTip().invalidate(reason: .actionPerformed)
                    MusicVideoPlayer.shared.toggle(for: song)
                }
                .modifier(MusicVideoMenu(song: anchors != nil ? song : nil, width: artworkSize, shownScale: shownScale))
                // The current page's, once Now Playing is open at rest.
                .popoverTip(anchors != nil && song != nil && MusicVideoFeature.isAvailable
                            ? MusicVideoTip() : nil,
                            arrowEdge: .top)
                // Drawn from its shape, not the cover's pixels: a blurred
                // copy of the cover redrawn every frame stalled the iPad's
                // large screen (scrolling the lyrics, moving the cover).
                .background {
                    ZStack {
                        PathShadow(cornerRadius: 12, opacity: 0.32, radius: 28, y: 18)
                        // Darker under a video: the same as in flight, and
                        // for a neighbour's card before, during and after
                        // the swipe.
                        if isVideoShaped { PathShadow(cornerRadius: 12, opacity: 0.32, radius: 28, y: 18).transition(.identity) }
                    }
                }
                // Whatever rebuilt the page, the shape always eases.
                .animation(.spring(duration: 0.6, bounce: 0.12), value: showsVideo)
                // A page handed another song (after a swipe) starts afresh:
                // its cover doesn't morph from the last song's video.
                .id(song?.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var artwork: some View {
        ArtworkImage(source: song?.artworkSource, cornerRadius: 12, points: artworkSize)
    }

    private var blurWidth: CGFloat {
        artworkSize * (1 + (opensLeading ? 1 : 0) + (opensTrailing ? 1 : 0))
    }

    /// The sharp artwork over one continuous blur of itself: its top and
    /// bottom edges mirrored above and below, blurred together so there's
    /// no seam, melting into the colors at the bottom. As wide as the page:
    /// pages swipe like panels.
    private var screenHeight: CGFloat {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds.height ?? .greatestFiniteMagnitude
    }

    private var bleedingArtwork: some View {
        let size = artworkSize
        // Down to the bottom of the screen, behind the controls.
        let below = size * 1.1
        let total = lift + size + below
        let source = song?.artworkSource
        let width = size * (1 + (opensLeading ? 1 : 0) + (opensTrailing ? 1 : 0))
        return ZStack {
            BleedingArtworkBlur(
                request: BleedingBlurRequest(
                    source: source, size: size, lift: lift, below: below,
                    opensLeading: opensLeading, opensTrailing: opensTrailing
                )
            )
            .frame(width: width, height: total)
            .mask {
                // The blur reaches past the screen: the melt into the
                // player's own background ends at the screen's bottom.
                NowPlayingArtworkStyle.extensionFade(start: (lift + size) / total, end: min(1, screenHeight / total))
            }
            .offset(x: ((opensTrailing ? size : 0) - (opensLeading ? size : 0)) / 2, y: (below - lift) / 2)

            BleedingArtworkSharp(source: source, points: size, anchors: anchors)
                .frame(width: size, height: size)
        }
        .allowsHitTesting(false)
    }
}

struct BleedingBlurRequest: Hashable {
    let source: ArtworkSource?
    let size: CGFloat
    let lift: CGFloat
    let below: CGFloat
    let opensLeading: Bool
    let opensTrailing: Bool

    /// The same cover with the other sides open.
    var variants: [BleedingBlurRequest] {
        [(false, false), (true, false), (false, true), (true, true)]
            .filter { $0 != (opensLeading, opensTrailing) }
            .map { BleedingBlurRequest(source: source, size: size, lift: lift, below: below, opensLeading: $0.0, opensTrailing: $0.1) }
    }

    static func == (a: Self, b: Self) -> Bool { a.key == b.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }

    var key: String {
        "\(source?.cacheKey ?? "-")|\(Int(size))|\(Int(lift))|\(Int(below))|\(opensLeading)|\(opensTrailing)"
    }
}

/// The blur behind the full-screen artwork, drawn once per song as a
/// single image: the artwork with its edges mirrored above and below (and
/// sideways into the void at the queue's ends), blurred with clamped
/// edges so nothing dark creeps in.
private struct BleedingArtworkBlur: View {
    let request: BleedingBlurRequest
    @State private var image: UIImage?
    @State private var key: String?

    var body: some View {
        let displayed = key == request.key ? image : BleedingBlurRenderer.cached(request)
        ZStack {
            if let displayed {
                Image(uiImage: displayed).resizable()
            }
        }
        .task(id: request.key) {
            if let cached = BleedingBlurRenderer.cached(request) {
                image = cached
                key = request.key
            } else {
                let rendered = await BleedingBlurRenderer.render(request)
                guard !Task.isCancelled else { return }
                image = rendered
                key = request.key
            }
            // A swipe rebuilds the pages and the one reaching the queue's
            // end opens a side: its other shapes are ready by then, no blink.
            for variant in request.variants where BleedingBlurRenderer.cached(variant) == nil {
                _ = await BleedingBlurRenderer.render(variant)
            }
        }
    }
}

@MainActor
enum BleedingBlurRenderer {
    private static let cache = NSCache<NSString, UIImage>()
    private static let context = CIContext(options: [.useSoftwareRenderer: false])
    /// Drawn small: it's blurred anyway.
    private static let scale: CGFloat = 0.25

    static func cached(_ request: BleedingBlurRequest) -> UIImage? {
        cache.object(forKey: request.key as NSString)
    }

    static func render(_ request: BleedingBlurRequest) async -> UIImage? {
        guard let source = request.source,
              let artwork = await ArtworkImageCache.shared.image(for: source, points: 160) else { return nil }
        let key = request.key
        let ciContext = context
        let s = scale
        let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let side = request.size * s
            let columns = 1 + (request.opensLeading ? 1 : 0) + (request.opensTrailing ? 1 : 0)
            let canvas = CGSize(width: side * CGFloat(columns), height: (request.lift + request.size + request.below) * s)
            let top = request.lift * s
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let drawn = UIGraphicsImageRenderer(size: canvas, format: format).image { renderer in
                let cg = renderer.cgContext
                for column in 0..<columns {
                    let flipsX = (request.opensLeading && column == 0) || (request.opensTrailing && column == columns - 1)
                    cg.saveGState()
                    cg.translateBy(x: CGFloat(column) * side, y: 0)
                    if flipsX {
                        cg.translateBy(x: side, y: 0)
                        cg.scaleBy(x: -1, y: 1)
                    }
                    // The artwork, then its top mirrored above and its
                    // bottom mirrored below (twice, the space below is
                    // taller than the artwork).
                    artwork.draw(in: CGRect(x: 0, y: top, width: side, height: side))
                    for y in [top - side, top + side] {
                        cg.saveGState()
                        cg.translateBy(x: 0, y: 2 * y + side)
                        cg.scaleBy(x: 1, y: -1)
                        artwork.draw(in: CGRect(x: 0, y: y, width: side, height: side))
                        cg.restoreGState()
                    }
                    artwork.draw(in: CGRect(x: 0, y: top + 2 * side, width: side, height: side))
                    cg.restoreGState()
                }
            }
            guard let input = CIImage(image: drawn) else { return nil }
            let extent = input.extent
            let blurred = input.clampedToExtent()
                .applyingGaussianBlur(sigma: 36 * s)
                .cropped(to: extent)
            guard let output = ciContext.createCGImage(blurred, from: extent) else { return nil }
            return UIImage(cgImage: output)
        }.value
        if let image { cache.setObject(image, forKey: key as NSString) }
        return image
    }
}

private struct BleedingArtworkSharp: UIViewRepresentable {
    let source: ArtworkSource?
    let points: CGFloat
    let anchors: PlayerModeTransitionAnchors?

    func makeUIView(context: Context) -> BleedingArtworkView { BleedingArtworkView() }

    func updateUIView(_ view: BleedingArtworkView, context: Context) {
        view.configure(source: source, points: points)
        anchors?.registerArtworkView(view, for: .large)
    }
}

/// The full-screen cover's sharp artwork, melting at both edges.
final class BleedingArtworkView: UIView {
    private let imageView = UIImageView()
    private let fadeMask = ArtworkFadeMaskView()
    private var key: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        addSubview(imageView)
        fadeMask.fades = true
        imageView.mask = fadeMask
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:)")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        fadeMask.frame = bounds
    }

    func configure(source: ArtworkSource?, points: CGFloat) {
        let key = source.map { "\($0)-\(points)" }
        guard key != self.key else { return }
        self.key = key
        guard let source else { imageView.image = nil; return }
        if let image = ArtworkImageCache.shared.cachedImage(for: source, points: points) {
            imageView.image = image
            return
        }
        imageView.image = ArtworkImageCache.shared.cachedImage(for: source, points: 160)
        Task { [weak self] in
            let image = await ArtworkImageCache.shared.image(for: source, points: points)
            guard let self, self.key == key else { return }
            self.imageView.image = image
        }
    }
}

/// "Full-Screen Artwork" in Settings › Now Playing.
enum NowPlayingArtworkStyle {
    static let storageKey = "nowPlayingFullScreenArtwork"

    /// Opaque down to just past the middle, then eased out (a linear melt
    /// shows as a band). Shared by the cover and the covers that fly in
    /// its place, so nothing changes at the hand-off.
    /// Both edges melt, eased, into the blurred extensions above and below.
    /// The top melts slowly, the bottom quicker (the title sits there).
    static let fadeStops: [(location: CGFloat, opacity: CGFloat)] = [
        (0, 0), (0.08, 0.2), (0.17, 0.52), (0.26, 0.82), (0.34, 1),
        (0.66, 1), (0.75, 0.84), (0.84, 0.55), (0.92, 0.22), (1, 0)
    ]

    /// Solid down to `start`, then eased out.
    static func extensionFade(start: CGFloat, end: CGFloat = 1) -> some View {
        // A smoothstep in many stops: no kink anywhere for the eye to catch.
        let steps = 24
        let fade = (0...steps).map { step -> Gradient.Stop in
            let t = CGFloat(step) / CGFloat(steps)
            // Smootherstep: flat at both ends, no edge where it starts or stops.
            let eased = t * t * t * (t * (t * 6 - 15) + 10)
            return .init(color: .black.opacity(1 - eased), location: start + (end - start) * t)
        }
        return LinearGradient(
            stops: [.init(color: .black, location: 0)] + fade,
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static var fade: some View {
        LinearGradient(
            stops: fadeStops.map { Gradient.Stop(color: .black.opacity($0.opacity), location: $0.location) },
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// A mask for a flying cover: solid while it is a card, melting at the
/// bottom like the full-screen artwork when `fades`. Both are views, so a
/// spring moving the cover carries the mask along (set its frame and
/// `fades` in the same animation).
final class ArtworkFadeMaskView: UIView {
    private final class GradientView: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
    }

    private let solid = UIView()

    var fades = false {
        didSet { solid.alpha = fades ? 0 : 1 }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        let gradient = GradientView()
        if let layer = gradient.layer as? CAGradientLayer {
            layer.colors = NowPlayingArtworkStyle.fadeStops.map { UIColor.black.withAlphaComponent($0.opacity).cgColor }
            layer.locations = NowPlayingArtworkStyle.fadeStops.map { NSNumber(value: Double($0.location)) }
        }
        solid.backgroundColor = .black
        for view in [gradient, solid] {
            view.frame = bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:)")
    }
}

// MARK: - Native GPU-Accelerated Player Background

struct PlayerBackgroundRepresentable: UIViewRepresentable {
    let artwork: ArtworkSource?
    /// Off outside the player (games): the motion artwork belongs to the
    /// song that's playing, not to the one shown.
    var showsMotion = true

    func makeUIView(context: Context) -> PlayerBackgroundUIView {
        let view = PlayerBackgroundUIView(showsMotion: showsMotion)
        view.update(source: artwork, animated: false)
        return view
    }

    func updateUIView(_ uiView: PlayerBackgroundUIView, context: Context) {
        uiView.update(source: artwork, animated: true)
    }
}

/// A soft shadow under a rounded rectangle, drawn from its outline: cheap
/// to draw, however large or wherever it moves.
struct PathShadow: UIViewRepresentable {
    var cornerRadius: CGFloat
    var opacity: Float
    var radius: CGFloat
    var y: CGFloat

    func makeUIView(context: Context) -> ShadowView {
        let view = ShadowView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.layer.shadowColor = UIColor.black.cgColor
        return view
    }

    func updateUIView(_ view: ShadowView, context: Context) {
        view.cornerRadius = cornerRadius
        view.layer.shadowOpacity = opacity
        view.layer.shadowRadius = radius
        view.layer.shadowOffset = CGSize(width: 0, height: y)
        view.setNeedsLayout()
    }

    final class ShadowView: UIView {
        var cornerRadius: CGFloat = 12
        private static let all = NSHashTable<ShadowView>.weakObjects()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            Self.all.add(self)
            // Built during a flight (a turn lays out a whole new page): its
            // shadow was cast on an empty place until the cover landed.
            if let root = Self.hiddenRoot, isDescendant(of: root) { alpha = 0 }
        }

        private static weak var hiddenRoot: UIView?

        /// Hidden while a cover flies to or from its place.
        static func setAlpha(_ alpha: CGFloat, in root: UIView) {
            hiddenRoot = alpha == 0 ? root : nil
            for view in all.allObjects where view.isDescendant(of: root) { view.alpha = alpha }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: cornerRadius).cgPath
        }
    }
}

final class PlayerBackgroundUIView: UIView {
    // 4 radial gradient spot layers near the 4 corners of the player
    private let spotLayers: [CAGradientLayer] = (0..<4).map { _ in
        let layer = CAGradientLayer()
        layer.type = .radial
        layer.startPoint = CGPoint(x: 0.5, y: 0.5)
        layer.endPoint = CGPoint(x: 1.0, y: 1.0)
        layer.locations = [0.0, 0.25, 0.55, 0.80, 1.0]
        return layer
    }

    private let scrimLayer = CALayer()
    private let vignetteLayer = CAGradientLayer()
    /// Above the colors, upright whatever this view's own turn.
    private let motionView: MotionArtworkView?

    private var currentSource: ArtworkSource?
    private var currentColors: [UIColor]?
    /// The cover's own colors, under a music video's while one shows.
    private var artworkColors: [UIColor]?
    private var videoObserver: NSObjectProtocol?

    init(showsMotion: Bool = true) {
        motionView = showsMotion ? MotionArtworkView() : nil
        super.init(frame: .zero)
        setupLayers()
        guard showsMotion else { return }
        videoObserver = NotificationCenter.default.addObserver(forName: MusicVideoPlayer.colorsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.followVideoColors() }
        }
    }

    /// Fades to the video's colors as its scenes change, and back to the
    /// cover's when it stops.
    private func followVideoColors() {
        // The cover's colors stay (the video's made a flat, muddy blur).
        guard Self.followsVideo else { return }
        if let colors = MusicVideoPlayer.shared.colors {
            applyColors(colors, animated: true, duration: 1.4)
        } else if let artworkColors {
            applyColors(artworkColors, animated: true, duration: 0.8)
        }
    }
    private static let followsVideo = true

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupLayers() {
        // Deep dark base (not pitch black so diffused colors blend softly into dark atmosphere)
        backgroundColor = UIColor(red: 0.05, green: 0.05, blue: 0.07, alpha: 1.0)
        clipsToBounds = true

        for spot in spotLayers {
            layer.addSublayer(spot)
        }

        // Scrim layer: gentle darkening so text, artwork, and buttons pop
        scrimLayer.backgroundColor = UIColor.black.withAlphaComponent(0.20).cgColor
        layer.addSublayer(scrimLayer)

        // Vignette layer: subtle darkening gradient toward bottom for playback controls
        vignetteLayer.startPoint = CGPoint(x: 0.5, y: 0)
        vignetteLayer.endPoint = CGPoint(x: 0.5, y: 1)
        updateVignetteColors()
        layer.addSublayer(vignetteLayer)

        if let motionView { addSubview(motionView) }
    }

    /// The card turns this view against the screen's turn so the colors
    /// stay put; the video turns back to stay upright.
    override var transform: CGAffineTransform {
        didSet { setNeedsLayout() }
    }

    private func updateVignetteColors() {
        vignetteLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.12).cgColor,
            UIColor.black.withAlphaComponent(0.38).cgColor
        ]
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        // Inside a rotation the color spots follow the screen's turn instead
        // of jumping to their new corners.
        let duration = UIView.inheritedAnimationDuration
        if duration > 0 {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        } else {
            CATransaction.setDisableActions(true)
        }

        scrimLayer.frame = bounds
        vignetteLayer.frame = bounds

        let angle = atan2(transform.b, transform.a)
        let sideways = Int((abs(angle) / (.pi / 2)).rounded()) % 2 == 1
        if let motionView {
            motionView.transform = .identity
            motionView.bounds.size = sideways ? CGSize(width: bounds.height, height: bounds.width) : bounds.size
            motionView.center = CGPoint(x: bounds.midX, y: bounds.midY)
            motionView.transform = CGAffineTransform(rotationAngle: -angle)
        }

        // Large spot diameter so the 4 blooms gracefully overlap in the center
        let spotDiameter = max(bounds.width, bounds.height) * 1.1

        // Center coordinates for the 4 spots near the 4 corners:
        // Top-Left, Top-Right, Bottom-Left, Bottom-Right
        let centers: [CGPoint] = [
            CGPoint(x: bounds.width * 0.12, y: bounds.height * 0.14), // Top-Left
            CGPoint(x: bounds.width * 0.88, y: bounds.height * 0.14), // Top-Right
            CGPoint(x: bounds.width * 0.12, y: bounds.height * 0.82), // Bottom-Left
            CGPoint(x: bounds.width * 0.88, y: bounds.height * 0.82)  // Bottom-Right
        ]

        for (index, spot) in spotLayers.enumerated() {
            let center = centers[index]
            spot.frame = CGRect(
                x: center.x - spotDiameter / 2,
                y: center.y - spotDiameter / 2,
                width: spotDiameter,
                height: spotDiameter
            )
        }

        CATransaction.commit()
    }

    private func spotCGColors(for color: UIColor) -> [CGColor] {
        return [
            color.withAlphaComponent(0.92).cgColor,
            color.withAlphaComponent(0.68).cgColor,
            color.withAlphaComponent(0.35).cgColor,
            color.withAlphaComponent(0.12).cgColor,
            color.withAlphaComponent(0.0).cgColor
        ]
    }

    func update(source: ArtworkSource?, animated: Bool) {
        if source == currentSource && currentColors != nil {
            return
        }
        currentSource = source
        guard let source else {
            artworkColors = Song.fallbackArtworkUIColors
            applyColors(Song.fallbackArtworkUIColors, animated: animated)
            return
        }
        Task { [weak self] in
            let colors = await Task.detached(priority: .userInitiated) {
                Song.playerArtworkUIColors(for: source)
            }.value
            guard let self, self.currentSource == source else { return }
            self.artworkColors = colors
            // Outside the player (Wrapped, games), the video's colors aren't
            // followed: the cover's, always.
            if !Self.followsVideo || self.motionView == nil || MusicVideoPlayer.shared.colors == nil {
                self.applyColors(colors, animated: animated)
            }
        }
    }

    private func applyColors(_ newColors: [UIColor], animated: Bool, duration: CFTimeInterval? = nil) {
        currentColors = newColors

        for (index, spot) in spotLayers.enumerated() {
            let color = newColors[safe: index] ?? newColors.first ?? Song.fallbackArtworkUIColors[index % Song.fallbackArtworkUIColors.count]
            let newCGColors = spotCGColors(for: color)

            guard animated, let oldColors = (spot.presentation()?.colors as? [CGColor]) ?? (spot.colors as? [CGColor]), !oldColors.isEmpty else {
                spot.removeAllAnimations()
                spot.colors = newCGColors
                continue
            }

            let animation = CABasicAnimation(keyPath: "colors")
            animation.fromValue = oldColors
            animation.toValue = newCGColors
            animation.duration = duration ?? (MusicPlayerService.shared.mixGlow != .none ? 1.6 : 0.85)
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            spot.colors = newCGColors
            spot.add(animation, forKey: "colorsTransition")
        }
    }
}


/// The line being sung, between the title and the scrubber, like Music.
/// A tap opens the lyrics. Its own view so only it follows the song.
struct NowPlayingLyricPreview: View {
    static let storageKey = "showPlayerLyricPreview"

    @ObservedObject var playerVM: PlayerViewModel
    /// Hidden under the lyrics: a still line, without the word-by-word
    /// drawing that runs every frame.
    var isActive = true
    /// The line being sung, followed here only.
    @ObservedObject private var lyricLine: LyricLineState

    init(playerVM: PlayerViewModel, isActive: Bool = true) {
        self.playerVM = playerVM
        self.isActive = isActive
        lyricLine = playerVM.lyricLine
    }
    @AppStorage(Self.storageKey) private var isEnabled = true
    @ObservedObject private var flight = LyricPreviewFlight.shared

    var body: some View {
        if isEnabled, playerVM.currentSongHasLRC, playerVM.currentLyrics?.lines.isEmpty == false {
            Button {
                LyricPreviewFlight.shared.arm()
                playerVM.showLyrics = true
            } label: {
                HStack(spacing: 8) {
                    lineView
                        // Where the line flies from as the lyrics open.
                        .background { LyricPreviewAnchor(text: lineText) }
                        // Its copy flies: gone at once, not faded with the
                        // rest (the chevron stays with the title).
                        .opacity(flight.hidesPreview ? 0 : 1)
                        .animation(nil, value: flight.hidesPreview)
                        .id(lineText)
                        .transition(.opacity)
                    Image(systemName: "chevron.forward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.62))
                    Spacer(minLength: 0)
                }
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.25), value: lineText)
            .accessibilityLabel("Lyrics: \(lineText)")
            .accessibilityHint("Opens the lyrics")
            .padding(.bottom, 14)
        }
    }

    @ViewBuilder
    private var lineView: some View {
        let line = lyricLine.line
        if isActive, let line, !line.isInstrumentalGap, let timings = playerVM.currentWordTimings[line.id], !timings.isEmpty {
            WordSyncedPreviewLine(text: line.text, timings: timings, lineEnd: lineEnd(after: line), playerService: playerVM.playerService)
        } else {
            Text(lineText)
                .font(Self.font)
                .foregroundStyle(.white)
                .lineLimit(1)
        }
    }

    static let font = Font.body.weight(.semibold)

    /// When the next line takes over: the scroll must have reached the end.
    private func lineEnd(after line: LyricsLine) -> TimeInterval? {
        playerVM.currentLyrics?.lines.first { $0.time > line.time }?.time
    }

    /// Before the first line and through instrumental breaks, the next
    /// line to come.
    private var lineText: String {
        if let line = lyricLine.line, !line.isInstrumentalGap { return line.text }
        let lines = playerVM.currentLyrics?.lines ?? []
        let now = lyricLine.line?.time ?? -.infinity
        return lines.first { $0.time > now && !$0.isInstrumentalGap }?.text ?? ""
    }
}


/// A word-synced line lights up as it is sung (no glow here) and, when too
/// long for its row, scrolls along with the singing instead of ending in an
/// ellipsis. Driven by the display, like the lyrics.
private struct WordSyncedPreviewLine: UIViewRepresentable {
    let text: String
    let timings: [WordTiming]
    let lineEnd: TimeInterval?
    let playerService: MusicPlayerService

    func makeUIView(context: Context) -> PreviewLineUIView {
        PreviewLineUIView()
    }

    func updateUIView(_ view: PreviewLineUIView, context: Context) {
        view.time = { [playerService] in playerService.preciseCurrentTime }
        view.configure(text: text, timings: timings, lineEnd: lineEnd)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PreviewLineUIView, context: Context) -> CGSize? {
        CGSize(width: min(uiView.textWidth, proposal.width ?? uiView.textWidth), height: 28)
    }
}

final class PreviewLineUIView: UIView {
    var time: (() -> TimeInterval)?
    private(set) var textWidth: CGFloat = 0

    private let strip = CALayer()
    private let dimLayer = CALayer()
    private let litLayer = CALayer()
    private let litMask = CAGradientLayer()
    private let edgeMask = CAGradientLayer()
    private var text = ""
    private var timings: [WordTiming] = []
    /// Where each word starts along the text, in points, and where it ends.
    private var wordStarts: [CGFloat] = []
    private lazy var link = PlaybackDisplayLink { [weak self] in self?.tick() }
    private var playerVisibility: AnyCancellable?

    /// The scroll's lag behind the singing, in seconds.
    private static let scrollSmoothing: TimeInterval = 0.45
    private var lineEnd: TimeInterval?
    private var scrollOffset: CGFloat?
    private var scrollTime: TimeInterval?

    private static let softEdge: CGFloat = 22
    private static let fade: CGFloat = 14

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        dimLayer.opacity = 0.45
        litMask.startPoint = CGPoint(x: 0, y: 0.5)
        litMask.endPoint = CGPoint(x: 1, y: 0.5)
        litMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor, UIColor.clear.cgColor]
        litLayer.mask = litMask
        strip.addSublayer(dimLayer)
        strip.addSublayer(litLayer)
        layer.addSublayer(strip)
        edgeMask.startPoint = CGPoint(x: 0, y: 0.5)
        edgeMask.endPoint = CGPoint(x: 1, y: 0.5)
        edgeMask.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        layer.mask = edgeMask
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(text: String, timings: [WordTiming], lineEnd: TimeInterval?) {
        // The line is over at the next line or with its last word, whichever
        // comes first.
        let ends = [lineEnd, timings.last?.end].compactMap { $0 }
        self.lineEnd = ends.min()
        link.wakeUp()
        guard text != self.text || timings != self.timings else { return }
        self.text = text
        self.timings = timings
        scrollOffset = nil
        scrollTime = nil
        let font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .semibold)
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.white])
        let size = attributed.size()
        textWidth = ceil(size.width)
        let image = UIGraphicsImageRenderer(size: CGSize(width: textWidth, height: ceil(size.height))).image { _ in
            attributed.draw(at: .zero)
        }.cgImage
        wordStarts = LyricWords.ranges(in: text).map {
            NSAttributedString(string: String(text[..<$0.lowerBound]), attributes: [.font: font]).size().width
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.contents = image
        litLayer.contents = image
        CATransaction.commit()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let height = dimLayer.contents.map { CGFloat(($0 as! CGImage).height) / max(traitCollection.displayScale, 1) } ?? bounds.height
        let frame = CGRect(x: 0, y: (bounds.height - height) / 2, width: textWidth, height: height)
        strip.frame = frame
        dimLayer.frame = CGRect(origin: .zero, size: frame.size)
        litLayer.frame = dimLayer.frame
        litMask.frame = dimLayer.frame
        edgeMask.frame = bounds
        CATransaction.commit()
        tick()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLink()
    }

    /// Only while it shows: the closed player's window is only hidden, and
    /// the line kept being drawn every frame there.
    private func updateLink() {
        if playerVisibility == nil {
            playerVisibility = NowPlayingVisibility.watch { [weak self] in self?.updateLink() }
        }
        link.stop()
        guard isOnScreen else { return }
        link.start()
    }

    /// The sung point, in points along the text: it glides from one word's
    /// start to the next over the time between them.
    private func sungPoint(at now: TimeInterval) -> CGFloat {
        let count = min(wordStarts.count, timings.count)
        guard count > 0, now >= timings[0].start else { return 0 }
        for index in 0..<count {
            let start = timings[index].start
            let next = index + 1 < count ? timings[index + 1].start : timings[index].end
            guard now < next else { continue }
            let progress = CGFloat(min(max((now - start) / max(next - start, 0.05), 0), 1))
            let from = wordStarts[index]
            let to = index + 1 < count ? wordStarts[index + 1] : textWidth
            return from + (to - from) * progress
        }
        return textWidth
    }

    private func tick() {
        guard textWidth > 0, bounds.width > 0, let now = time?() else { return }
        let point = sungPoint(at: now)
        let available = bounds.width
        let overflow = max(textWidth - available, 0)
        // Starts moving once the singing reaches the middle, then keeps the
        // sung point there. The target follows each word's own pace, so the
        // scroll eases toward it rather than copying its changes of speed.
        // It aims a lag ahead, so on average it is where the singing is,
        // and has reached the end of the line by the time the line ends.
        let ahead = sungPoint(at: now + Self.scrollSmoothing)
        let target = min(max(ahead - available * 0.5, 0), overflow)
        var offset: CGFloat
        if let last = scrollOffset, let lastTime = scrollTime, now >= lastTime, now - lastTime < 0.25 {
            let smoothing = 1 - exp(-(now - lastTime) / Self.scrollSmoothing)
            offset = last + (target - last) * CGFloat(smoothing)
            // Easing alone only gets close: over the line's last moments the
            // scroll closes the gap to the end exactly by the time it ends.
            if let lineEnd, lineEnd - now < Self.scrollSmoothing, offset < overflow {
                let share = min((now - lastTime) / max(lineEnd - now, 1.0 / 120), 1)
                offset = max(offset, last + (overflow - last) * CGFloat(share))
            }
        } else {
            offset = target
        }
        scrollOffset = offset
        scrollTime = now
        // Rests once paused and the scroll has caught up.
        link.note(time: now, settled: abs(target - offset) < 0.1)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        strip.frame.origin.x = -offset
        // The lit part ends in a soft edge, fully lit once the line is sung.
        let edge = Self.softEdge / textWidth
        let lit = point >= textWidth ? 1 + edge : point / textWidth
        litMask.locations = [0, NSNumber(value: Double(max(lit - edge, 0))), NSNumber(value: Double(lit)), 1]
        // Edges fade only where they cut text off.
        let left = min(offset, Self.fade) / available
        let right = min(overflow - offset, Self.fade) / available
        edgeMask.locations = [0, NSNumber(value: Double(left)), NSNumber(value: Double(1 - right)), 1]
        CATransaction.commit()
    }
}

/// The Now Playing menu's translation item, when Lyrics Translation is on.
/// Its own view: the translator's updates don't redraw the player.
private struct TranslateLyricsMenuItem: View {
    let onTranslate: () -> Void
    /// The lyrics are already in the language of Settings.
    let onAskLanguage: () -> Void
    @ObservedObject private var translator = LyricsTranslator.shared
    @AppStorage(LyricsTranslator.enabledKey) private var isEnabled = false

    var body: some View {
        if isEnabled {
            if translator.isRequested {
                Button("Show Original Lyrics", systemImage: "character.bubble") {
                    translator.setTranslated(false)
                }
            } else {
                Button("Translate Lyrics", systemImage: "translate") {
                    if translator.isAlreadyInTarget {
                        onAskLanguage()
                    } else {
                        translator.setTranslated(true)
                        onTranslate()
                    }
                }
            }
        }
    }
}

/// Asked to translate lyrics already in the language of Settings: another
/// language, for this song only.
private struct TranslationLanguageSheet: View {
    let onPick: (Locale.Language) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var languages: [Locale.Language] = []
    /// The last one picked here comes first.
    @AppStorage("lyricsTranslationOtherTarget") private var lastPick = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ordered, id: \.minimalIdentifier) { language in
                        Button {
                            lastPick = language.minimalIdentifier
                            onPick(language)
                            dismiss()
                        } label: {
                            Text(LyricsTranslator.displayName(of: language))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                    }
                } header: {
                    Text("These lyrics are already in your language. The one you choose is for this song only.")
                        .textCase(nil)
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle("Translate Into")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            let own = LyricsTranslator.shared.lyricsLanguage?.languageCode
            languages = await LyricsTranslator.plainTargets().filter { $0.languageCode != own }
        }
    }

    private var ordered: [Locale.Language] {
        languages.filter { $0.minimalIdentifier == lastPick } + languages.filter { $0.minimalIdentifier != lastPick }
    }
}

/// Touch and hold the music video: back to the cover, another video, or
/// VibePod's own full screen.
private struct MusicVideoMenu: ViewModifier {
    let song: Song?
    let width: CGFloat
    /// The video's scale on screen, if it's drawn larger and shrunk: the
    /// preview comes up as large as it looks, not as it's drawn.
    var shownScale: ShownArtworkScale?
    @ObservedObject private var musicVideo = MusicVideoPlayer.shared

    private var showsVideo: Bool { song != nil && musicVideo.shownSongID == song?.id }

    func body(content: Content) -> some View {
        content.contextMenu {
            // While the video is wanted (shown, or not found).
            if let song, musicVideo.isWanted(for: song) {
                Button("Show Cover", systemImage: "photo") {
                    MusicVideoPlayer.shared.toggle(for: song)
                }
                // A mashup: the clip of its other song.
                if let side = musicVideo.otherMashupSide(of: song) {
                    if side == .vocals {
                        Button("Vocals’ Video", systemImage: "music.mic") { MusicVideoPlayer.shared.showMashupClip(.vocals, for: song) }
                    } else {
                        Button("Music’s Video", systemImage: "music.note") { MusicVideoPlayer.shared.showMashupClip(.music, for: song) }
                    }
                }
                Button("Wrong Video/Timing?", systemImage: "rectangle.stack.badge.play") {
                    MusicVideoPlayer.shared.picksAnotherVideo = true
                }
                if showsVideo {
                    Button("Show Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                        MusicVideoPlayer.shared.enterFullScreen()
                    }
                }
                if MusicVideoPlayer.shared.youTubeURL(for: song) != nil {
                    Button("Open in YouTube", systemImage: "play.rectangle") {
                        // Where it is at the tap, not when the menu opened.
                        guard let url = MusicVideoPlayer.shared.youTubeURL(for: song) else { return }
                        // The YouTube app takes its links; Safari otherwise.
                        if MusicPlayerService.shared.isPlaying { MusicPlayerService.shared.pause() }
                        UIApplication.shared.open(url)
                    }
                }
            }
        } preview: {
            ScaledMenuPreview(scale: shownScale) { scale in preview(width: width * scale) }
        }
        // The menu's icons in the cover's colors, like the ··· menu.
        .tint(song?.coverMenuTint ?? .white)
    }

    /// The video itself, carried into the menu's preview (it keeps
    /// playing there, and on its way back), its still under it.
    @ViewBuilder private func preview(width: CGFloat) -> some View {
        if showsVideo, let still = musicVideo.still {
            let size = MusicVideoPlayer.videoSize(side: width)
            Self.fitting(size) {
                Image(uiImage: still)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            }
            .overlay(MusicVideoHost(role: .flight, carriesInside: true))
        } else {
            Self.fitting(CGSize(width: width, height: width)) {
                ArtworkImage(source: song?.artworkSource, cornerRadius: 0, points: width)
            }
        }
    }

    /// As large as on screen, or smaller when the menu leaves less room
    /// (sideways): at a fixed size, iOS cut its edges instead.
    private static func fitting(_ size: CGSize, @ViewBuilder content: () -> some View) -> some View {
        Color.clear
            .overlay { content() }
            .clipped()
            .aspectRatio(size.width / max(1, size.height), contentMode: .fit)
            .frame(idealWidth: size.width, maxWidth: size.width, idealHeight: size.height, maxHeight: size.height)
    }
}

/// A cover page's scale on screen, read when its menu opens (it changes
/// with every pause: no redraw for it).
final class ShownArtworkScale {
    var value: CGFloat = 1
}

/// Builds a menu's preview at the scale its view is shown at, read as the
/// menu opens.
private struct ScaledMenuPreview<Content: View>: View {
    let scale: ShownArtworkScale?
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        content(scale?.value ?? 1)
    }
}

/// The upright lyrics' header: the small cover in the corner beside the
/// title, or the music video up top at the cover's width with the title
/// under it. One cover morphs between the two with the video's spring.
private struct LyricsNowPlayingHeader: View {
    let song: Song?
    let videoWidth: CGFloat
    /// How far a swipe on the video carries a song: the screen's width, so
    /// the neighbours come in from its edge.
    let pageWidth: CGFloat
    let previous: Song?
    let next: Song?
    let artwork: AnyView
    let compactText: AnyView
    let compactMenu: AnyView
    let infoRow: AnyView
    let onTap: () -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    @ObservedObject private var musicVideo = MusicVideoPlayer.shared

    /// The video's offset while it's swiped.
    @State private var swipe: CGFloat = 0
    /// Thrown to a neighbour, until that song plays: from which song, and
    /// the side its cover lands at.
    @State private var landing: Landing?
    /// The song swiped to, without its video: its cover stays where it
    /// landed (a square as tall as the video) until it folds into its
    /// corner, or its own video takes its place.
    @State private var landedSide: CGFloat?
    @State private var settle: Task<Void, Never>?
    /// While the screen turns the neighbours, a screen away, swing through
    /// the corners: out, like the cover pages (see `hidesPages`).
    @State private var hidesNeighbours = FullscreenCoverPager.Controller.hidesPages

    private struct Landing: Equatable {
        let from: UUID?
        let side: CGFloat
    }

    private static let side: CGFloat = 56
    private static let inset: CGFloat = 24

    /// The video's, and its neighbours': the same before, during and after
    /// a swipe.
    private static var largeShadow: some View {
        ZStack {
            PathShadow(cornerRadius: 12, opacity: 0.32, radius: 28, y: 18)
            PathShadow(cornerRadius: 12, opacity: 0.32, radius: 28, y: 18)
        }
    }

    var body: some View {
        let shows = musicVideo.holdsPlace(of: song?.id)
        let video = MusicVideoPlayer.videoSize(side: musicVideo.aspect < 1 ? videoWidth * 0.6 : videoWidth)
        // The song swiped to is here, before the state catches up: drawn
        // landed from its first frame.
        let arrived = landing.map { $0.from != song?.id } ?? false
        let square = arrived ? landing?.side : landedSide
        let expanded = shows || square != nil
        // An upright clip stays shorter here: the lyrics need the room.
        let size = shows ? video : square.map { CGSize(width: $0, height: $0) } ?? CGSize(width: Self.side, height: Self.side)
        // Under the video, or level with the small cover.
        let rowTop = expanded ? size.height + 16 : 0
        ZStack(alignment: .topLeading) {
            HStack(spacing: 12) {
                compactText.frame(maxWidth: .infinity, alignment: .leading)
                compactMenu
            }
            .frame(height: 60)
            .padding(.leading, Self.inset + Self.side + 12)
            .padding(.trailing, Self.inset)
            .padding(.top, rowTop)
            .opacity(expanded ? 0 : 1)
            .allowsHitTesting(!expanded)

            infoRow
                .padding(.horizontal, 28)
                .padding(.top, rowTop)
                .opacity(expanded ? 1 : 0)
                .allowsHitTesting(expanded)

            artwork
                .frame(width: size.width, height: size.height)
                // Just swiped to: drawn here too, the video's place can be
                // empty for a frame as it lands.
                .overlay {
                    if shows, let still = musicVideo.carryStill {
                        Image(uiImage: still)
                            .resizable()
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .allowsHitTesting(false)
                            .transition(.identity)
                    }
                }
                // As dark as on the cover page and in flight, where the
                // place and the video each cast one (the video's own
                // doesn't show here; the small cover's, below, needs an
                // image under it to cast one).
                .background {
                    Self.largeShadow
                        .opacity(expanded ? 1 : 0)
                        .allowsHitTesting(false)
                }
                .contentShape(RoundedRectangle(cornerRadius: expanded ? 12 : 6, style: .continuous))
                .onTapGesture(perform: onTap)
                .allowsHitTesting(MusicVideoFeature.isAvailable)
                .modifier(MusicVideoMenu(song: song, width: videoWidth))
                .gesture(SidewaysPan(isEnabled: shows && pageWidth > 0, onChange: { drag($0) }, onEnd: { release($0, velocity: $1) }))
                // The small cover's only: large, it came on top of the two
                // above whenever an image was there (just swiped to).
                .shadow(color: .black.opacity(expanded ? 0 : 0.26), radius: 12, y: 7)
                // The songs on either side, a screen away: a swipe brings
                // one in from the edge, as tall as the video (a cover as
                // tall as the screen is wide would cover the title).
                .overlay(alignment: .top) {
                    if shows {
                        ZStack(alignment: .top) {
                            neighbour(previous, video: video)
                                .offset(x: -pageWidth)
                            neighbour(next, video: video)
                                .offset(x: pageWidth)
                        }
                        .opacity(hidesNeighbours ? 0 : 1)
                        .allowsHitTesting(false)
                    }
                }
                .offset(x: arrived ? 0 : swipe)
                .padding(.top, expanded ? 0 : 2)
                .padding(.leading, expanded ? 0 : Self.inset)
                .frame(maxWidth: .infinity, alignment: expanded ? .top : .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // A swipe's landing is a plain cut, whatever still moves around it:
        // animated, the slide played again.
        .transaction(value: song?.id) { [lands = landing != nil] transaction in
            guard lands else { return }
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        // Not on a swipe's landing (the video gone, the square there at
        // once): only when the header opens or folds.
        .animation(.spring(duration: 0.6, bounce: 0.12), value: expanded)
        .onChange(of: song?.id) { _, id in
            guard let landing, landing.from != id else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                landedSide = landing.side
                self.landing = nil
                swipe = 0
            }
            settleLanding()
        }
        .onChange(of: shows) { _, shows in
            // Its own video came: it takes the square's place.
            guard shows else { return }
            settle?.cancel()
            landedSide = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: FullscreenCoverPager.Controller.neighboursNotification)) { _ in
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { hidesNeighbours = FullscreenCoverPager.Controller.hidesPages }
        }
        .onDisappear {
            settle?.cancel()
            landedSide = nil
            landing = nil
            swipe = 0
        }
    }

    @ViewBuilder
    private func neighbour(_ song: Song?, video: CGSize) -> some View {
        if let song, musicVideo.carries(into: song) {
            // Its video takes over in the same frame.
            let shape = musicVideo.carriedShape(for: song)
            MusicVideoCarryPreview(song: song, size: MusicVideoPlayer.videoSize(side: shape < 1 ? videoWidth * 0.6 : videoWidth, aspect: shape))
                .background { Self.largeShadow }
        } else if let song {
            let side = video.height
            ArtworkImage(source: song.artworkSource, cornerRadius: 12, points: side)
                .frame(width: side, height: side)
                .background { Self.largeShadow }
        }
    }

    private func drag(_ translation: CGFloat) {
        guard landing == nil else { return }
        settle?.cancel()
        // No song that way: the video gives a little, then holds.
        let toward = translation < 0 ? next : previous
        if abs(translation) > 4 { MusicVideoPlayer.shared.prepareCarry(for: toward) }
        guard toward == nil else {
            swipe = translation
            return
        }
        let reach = max(1, pageWidth)
        swipe = (1 - 1 / (abs(translation) * 0.55 / reach + 1)) * reach * (translation < 0 ? -1 : 1)
    }

    private func release(_ translation: CGFloat, velocity: CGFloat) {
        guard landing == nil else { return }
        let projected = translation + velocity * 0.2
        let direction = projected < -pageWidth * 0.4 ? 1 : projected > pageWidth * 0.4 ? -1 : 0
        guard direction != 0, (direction > 0 ? next : previous) != nil else {
            withAnimation(.spring(duration: 0.45, bounce: 0.18)) { swipe = 0 }
            return
        }
        let target = -CGFloat(direction) * pageWidth
        let distance = target - swipe
        // Carried on at the finger's speed.
        let speed = abs(distance) > 1 ? velocity / distance : 0
        let side = MusicVideoPlayer.videoSize(side: musicVideo.aspect < 1 ? videoWidth * 0.6 : videoWidth).height
        let from = song?.id
        // The title and the lyrics make room for its shape on the way. On
        // its own: the landing only waits for the slide.
        if let toward = direction > 0 ? next : previous {
            withAnimation(.smooth(duration: 0.35)) { musicVideo.takeShape(of: toward) }
        }
        withAnimation(.interpolatingSpring(duration: 0.4, bounce: 0, initialVelocity: max(0, speed)), completionCriteria: .logicallyComplete) {
            swipe = target
        } completion: {
            landing = Landing(from: from, side: side)
            MusicVideoPlayer.shared.noteSwipe()
            if direction > 0 { onNext() } else { onPrevious() }
            // The song never changed (the end of the queue): back.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard landing?.from == from, song?.id == from else { return }
                landing = nil
                withAnimation(.spring(duration: 0.45, bounce: 0.18)) {
                    swipe = 0
                    musicVideo.takeOwnShape()
                }
            }
        }
    }

    /// The landed cover folds into its corner, unless the song's own video
    /// is on its way: then it waits for it a moment, and takes its shape.
    private func settleLanding() {
        settle?.cancel()
        settle = Task { @MainActor in
            // A beat for the player to ask for the new song's video.
            try? await Task.sleep(for: .milliseconds(150))
            var waited = 0.15
            while !Task.isCancelled, waited < 3,
                  let wanted = MusicVideoPlayer.shared.wantedSongID, wanted != MusicVideoPlayer.shared.shownSongID {
                try? await Task.sleep(for: .milliseconds(100))
                waited += 0.1
            }
            guard !Task.isCancelled, landedSide != nil else { return }
            withAnimation(.spring(duration: 0.6, bounce: 0.12)) { landedSide = nil }
        }
    }
}

/// A pan that only starts sideways: an upright drag still pulls the player
/// down, or scrolls.
private struct SidewaysPan: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onChange: (CGFloat) -> Void
    /// The translation and velocity on release (none if cancelled).
    let onEnd: (CGFloat, CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: nil)
            return abs(velocity.x) > abs(velocity.y) * 1.2
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        pan.isEnabled = isEnabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        if pan.isEnabled != isEnabled { pan.isEnabled = isEnabled }
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        switch pan.state {
        case .began, .changed: onChange(pan.translation(in: nil).x)
        case .ended: onEnd(pan.translation(in: nil).x, pan.velocity(in: nil).x)
        case .cancelled, .failed: onEnd(0, 0)
        default: break
        }
    }
}

/// A server song's download, from a "…" menu: download, cancel or remove.
struct ServerDownloadMenuItem: View {
    let song: Song
    @ObservedObject private var downloads = SubsonicDownloads.shared

    var body: some View {
        if song.isDownloaded {
            Button("Remove Download", systemImage: "arrow.down.circle.dotted") {
                downloads.removeDownloads([song])
            }
        } else if downloads.isPending(song) {
            Button("Cancel Download", systemImage: "xmark.circle") {
                downloads.cancel([song])
            }
        } else {
            Button("Download", systemImage: "arrow.down.circle") {
                downloads.download([song])
            }
        }
    }
}
