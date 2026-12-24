import SwiftUI
import UniformTypeIdentifiers
import Combine

struct ContentView: View {
    @StateObject private var libraryService: LibraryService
    @StateObject private var libraryVM: LibraryViewModel
    /// Not observed: the player publishes on every lyric line, and each
    /// change would rebuild the whole tab view (sidebar included). The root
    /// follows only what it shows, through `chrome`.
    private let playerVM: PlayerViewModel
    @StateObject private var chrome: PlayerChrome
    @StateObject private var importService: FileImportService
    @StateObject private var router = AppRouter()
    @AppStorage(AppTint.storageKey) private var tintColorRawValue = AppTint.infused.rawValue
    @ObservedObject private var infused = InfusedTint.shared
    @ObservedObject private var cloudSync = CloudSync.shared
    @ObservedObject private var coverPrompt = MissingCoverPrompt.shared
    @AppStorage(AppAppearance.storageKey) private var appearanceRawValue = AppAppearance.dark.rawValue

    init() {
        let model = AppModel.shared
        _libraryService = StateObject(wrappedValue: model.libraryService)
        _libraryVM = StateObject(wrappedValue: model.libraryVM)
        playerVM = model.playerVM
        _chrome = StateObject(wrappedValue: PlayerChrome(playerVM: model.playerVM))
        _importService = StateObject(wrappedValue: model.importService)
    }

    private var appTint: AppTint {
        AppTint(rawValue: tintColorRawValue) ?? .infused
    }

    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage(IPadNavigation.storageKey) private var iPadNavigation = IPadNavigation.tabBar.rawValue

    /// The native sidebar, when asked for, on a regular-width screen;
    /// always on the Mac, like Music.
    private var usesSidebar: Bool {
        MacApp.isActive || (sizeClass == .regular && iPadNavigation == IPadNavigation.sidebar.rawValue)
    }

    /// A large screen (an iPad, an unfolded iPhone Duo) wide enough for the
    /// wide bar. Kept rather than the window's size: the keyboard changed
    /// that, and re-ran this whole view on each show and hide.
    @State private var windowFitsWideBar = false

    /// Music's wide player bar instead of the mini player: on the Mac, and
    /// on a large screen (an iPad, an unfolded iPhone Duo) wide enough for it.
    private var usesWideBar: Bool {
        MacApp.isActive || windowFitsWideBar
    }

    @State private var tabBarStandsAside = false
    @State private var whatsNew: WhatsNew.Content?

    /// Wide screen with the bottom bar: the player floats above it. Beside a
    /// tab bar standing on the side (an iPhone Duo's screens), it floats at
    /// the bottom.
    private var usesFloatingMiniPlayer: Bool {
        !usesSidebar && (sizeClass == .regular || usesWideBar || tabBarStandsAside)
    }

    private var showsFloatingMiniPlayer: Bool {
        usesFloatingMiniPlayer && chrome.hasSong
    }

    /// Beside the sidebar, the wide bar floats at the bottom of every page,
    /// like Music's.
    private var usesPagePlayerBar: Bool {
        usesSidebar && usesWideBar
    }

    private var showsPagePlayerBar: Bool {
        usesPagePlayerBar && chrome.hasSong
    }

    /// What the pages leave free at their bottom for a floating player.
    private var playerRoom: CGFloat {
        if showsPagePlayerBar { return MacPlayerBar.reservedHeight }
        guard showsFloatingMiniPlayer else { return 0 }
        return (usesWideBar ? MacPlayerBar.height : FloatingMiniPlayerState.height) + FloatingMiniPlayerState.spacing
    }

    @ViewBuilder
    private var tabs: some View {
        if usesSidebar {
            sidebarTabs
        } else {
            barTabs
        }
    }

    private var barTabs: some View {
        TabView(selection: router.tabSelection) {
            ForEach(router.visibleTabs) { tab in
                Tab(tab.title, systemImage: tab.systemImage, value: tab, role: tab == .search ? .search : nil) {
                    tabContent(tab)
                }
                // Songs held over it open the playlists, to drop them on one.
                .springLoadingBehavior(tab == .playlists ? .enabled : .automatic)
            }
        }
        // Compact for the tab view only: the tab bar stays at the bottom
        // on iPad, as on iPhone.
        .environment(\.horizontalSizeClass, .compact)
    }

    /// Every section of the library in the sidebar, like Music on iPad;
    /// hidden, the top bar shows Library, each section and Search.
    private var sidebarTabs: some View {
        TabView(selection: router.tabSelection) {
            sidebarTab(.library)
            if MacApp.isActive {
                // A plain tab on the Mac: as the search tab, the system took
                // the field's focus back as soon as it was clicked.
                Tab(AppTab.search.title, systemImage: AppTab.search.systemImage, value: AppTab.search) {
                    tabContent(.search)
                }
            }
            // Not in sections: with the sidebar hidden, a section was a
            // single item of the top bar, opening the last of its pages
            // with no way to pick another.
            ForEach([AppTab.playlists, .albums, .assistant, .games, .stats]) { sidebarTab($0) }
            if !MacApp.isActive {
                Tab(AppTab.search.title, systemImage: AppTab.search.systemImage, value: AppTab.search, role: .search) {
                    tabContent(.search)
                }
            }
            // Reached from the button at the bottom of the sidebar.
            Tab(AppTab.settings.title, systemImage: AppTab.settings.systemImage, value: AppTab.settings) {
                tabContent(.settings)
            }
            .defaultVisibility(.hidden, for: .sidebar)
            .defaultVisibility(.hidden, for: .tabBar)
        }
        .tabViewStyle(.sidebarAdaptable)
        .defaultAdaptableTabBarPlacement(.sidebar)
        .tabViewSidebarBottomBar {
            Button {
                // Their own page; clicked again, back to their first
                // page, like the sidebar's other rows.
                if router.selectedTab == .settings {
                    NotificationCenter.default.post(name: SettingsTabPage.popToRoot, object: nil)
                }
                router.selectedTab = .settings
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                    .background {
                        // Selected like the sidebar's rows.
                        if router.selectedTab == .settings {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(uiColor: AppTint.current.uiColor))
                        }
                    }
                    .foregroundStyle(router.selectedTab == .settings ? Color.white : Color.primary)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, MacApp.isActive ? 10 : 0)
            .padding(.bottom, MacApp.isActive ? 6 : 0)
        }
    }

    private func sidebarTab(_ tab: AppTab) -> some TabContent<AppTab> {
        // Every one of them in the top bar too (the sidebar hidden): the
        // tab bar's own choice of tabs is for the bottom bar.
        Tab(tab.title, systemImage: tab.systemImage, value: tab) {
            tabContent(tab)
        }
        // Songs held over it open the playlists, to drop them on one.
        .springLoadingBehavior(tab == .playlists ? .enabled : .automatic)
    }

    var body: some View {
        tabs
        // The floating mini player stays put: the bar doesn't shrink under it.
        .tabBarMinimizeBehavior(usesFloatingMiniPlayer ? .never : .onScrollDown)
        .tabViewBottomAccessory(isEnabled: chrome.hasSong && !usesFloatingMiniPlayer && !usesPagePlayerBar) {
            MiniPlayerView()
                .modifier(PlayLaterDrop())
        }
        .overlay {
            if showsFloatingMiniPlayer {
                FloatingMiniPlayer()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.35), value: showsFloatingMiniPlayer)
        .onChange(of: playerRoom, initial: true) { _, room in
            FloatingMiniPlayerState.shared.reservedHeight = room
        }
        .onChange(of: usesWideBar, initial: true) { _, wide in
            FloatingMiniPlayerState.shared.usesWideBar = wide
        }
        .onGeometryChange(for: Bool.self) { proxy in
            LargeScreen.contains(proxy.size) && proxy.size.width >= MacPlayerBar.minimumWindowWidth
        } action: { windowFitsWideBar = $0 }
        .onReceive(FloatingMiniPlayerState.shared.$tabBarStandsAside.removeDuplicates()) { tabBarStandsAside = $0 }
        .background {
            NowPlayingHost(playerVM: playerVM, libraryVM: libraryVM, router: router, importService: importService)
        }
        .libraryFileImporter(isActive: !chrome.showPlayer)
        .modifier(MacDropImportIfNeeded())
        .fullScreenCover(item: $libraryVM.coversSnakeSession) { session in
            CoversSnakeGameView(session: session, playerVM: playerVM) {
                libraryVM.coversSnakeSession = nil
            }
            .portraitLocked()
            .macCoversWindow()
        }
        .fullScreenCover(item: $libraryVM.guessLyricsSession) { session in
            GuessTheNextLyricsGameView(session: session, playerVM: playerVM) {
                libraryVM.guessLyricsSession = nil
            }
            .portraitLocked()
            .macCoversWindow()
        }
        .fullScreenCover(item: $libraryVM.whoSingsSession) { session in
            WhoSingsGameView(session: session, playerVM: playerVM) {
                libraryVM.whoSingsSession = nil
            }
            .portraitLocked()
            .macCoversWindow()
        }
        .fullScreenCover(item: $libraryVM.whatSongSession) { session in
            WhatSongIsThatGameView(session: session, playerVM: playerVM) {
                libraryVM.whatSongSession = nil
            }
            .portraitLocked()
            .macCoversWindow()
        }
        .modifier(VideoImportPresenter(router: router, libraryVM: libraryVM))
        .sheet(item: $router.assistant) { mode in
            AssistantView(mode: mode)
                .environmentObject(libraryVM)
                .environmentObject(playerVM)
                .environmentObject(router)
                .modifier(StoredAppTint())
        }
        .sheet(item: $libraryVM.autolistEditor) { request in
            AutolistEditorView(request: request)
                .environmentObject(libraryVM)
                .environmentObject(router)
        }
        .sheet(isPresented: $libraryVM.showsSpotifyMatch) {
            SpotifyMatchSheet(libraryService: libraryVM.libraryService)
                .ignoresSafeArea()
        }
        // Shown once the player closes, like the other root presentations.
        .sheet(item: Binding(
            get: { chrome.showPlayer ? nil : libraryVM.playlistEditor },
            set: { libraryVM.playlistEditor = $0 }
        )) { request in
            NavigationStack {
                PlaylistEditorView(request: request)
            }
            .environmentObject(libraryVM)
            .environmentObject(router)
        }
        .sheet(item: Binding(
            get: { chrome.showPlayer ? nil : libraryVM.playlistPicker },
            set: { libraryVM.playlistPicker = $0 }
        )) { target in
            PlaylistPickerSheet(target: target)
                .environmentObject(libraryVM)
                .environmentObject(router)
        }
        .sheet(item: Binding(
            get: { chrome.showPlayer ? nil : libraryVM.songEditor },
            set: { libraryVM.songEditor = $0 }
        )) { song in
            SongEditorView(song: song)
                .environmentObject(libraryVM)
        }
        .sheet(item: Binding(
            get: { chrome.showPlayer ? nil : libraryVM.songInfo },
            set: { libraryVM.songInfo = $0 }
        )) { song in
            SongInfoView(song: song)
                .environmentObject(libraryVM)
        }
        .sheet(item: Binding(
            get: { chrome.showPlayer ? nil : libraryVM.albumCoverPicker },
            set: { libraryVM.albumCoverPicker = $0 }
        )) { album in
            AlbumCoverPicker(album: album)
                .environmentObject(libraryVM)
        }
        .alert("Import", isPresented: Binding(
            get: { importService.lastError != nil },
            set: { if !$0 { importService.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importService.lastError ?? "")
        }
        .alert("Some Songs Weren't Imported", isPresented: Binding(
            get: { libraryService.importNotice != nil },
            set: { if !$0 { libraryService.importNotice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(libraryService.importNotice ?? "")
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                StatusToast(message: libraryService.activityMessage ?? chrome.playbackError, showsProgress: libraryService.activityMessage != nil)
                ResumeBanner(offer: chrome.showPlayer ? nil : cloudSync.resumeOffer) { offer in
                    cloudSync.resume(offer)
                } dismiss: {
                    cloudSync.resumeOffer = nil
                }
                MissingCoverBanner(prompt: coverPrompt, isHidden: chrome.showPlayer)
                UndoBanner()
            }
        }
        .sheet(item: Binding(
            get: { chrome.showPlayer ? nil : coverPrompt.picker },
            set: { coverPrompt.picker = $0 }
        )) { album in
            AlbumCoverPicker(album: album)
                .environmentObject(libraryVM)
        }
        .task { MissingCoverPrompt.shared.start(libraryVM: libraryVM) }
        .task {
            // Once the launch has settled; not over a player opened from a
            // widget (next launch, then).
            try? await Task.sleep(for: .seconds(0.8))
            guard !chrome.showPlayer else { return }
            whatsNew = WhatsNew.pending(libraryIsEmpty: libraryService.songs.isEmpty)
        }
        .sheet(item: $whatsNew) { content in
            WhatsNewView(content: content) { action in
                // Once the sheet is gone.
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    switch action {
                    case .games: router.openSettings(at: .games)
                    case .importVideo: router.picksVideoFromPhotos = true
                    case .assistant: router.assistant = .text
                    case .programs: router.openPlaylists()
                    }
                }
            }
        }
        .onOpenURL(perform: handleWidgetURL)
        .onReceive(SiriRouting.shared.$route.compactMap { $0 }) { route in
            SiriRouting.shared.route = nil
            playerVM.showPlayer = false
            router.assistant = nil
            router.openInLibrary(route)
        }
        .onReceive(SiriRouting.shared.$openAssistant.compactMap { $0 }) { mode in
            SiriRouting.shared.openAssistant = nil
            playerVM.showPlayer = false
            router.assistant = mode
        }
        .task {
            SiriIndex.shared.start()
            ProgramRemote.shared.start()
            QuickPlayRemote.shared.start()
        }
        .task { PlaylistShareService.shared.start(libraryVM: libraryVM) }

        // Folding or unfolding an iPhone Duo moves the app to the other
        // screen, which may turn sideways (or no longer may).
        .onGeometryChange(for: Bool.self) { LargeScreen.contains($0.size) } action: { _ in
            OrientationLock.refresh()
        }
        .onChange(of: chrome.showPlayer, initial: true) { _, isOpen in
            OrientationLock.isPlayerOpen = isOpen
            MacChrome.shared.isPlayerOpen = isOpen
        }
        .onAppear { router.launchGame = launch }
        .onChange(of: usesSidebar, initial: true) { _, uses in
            router.usesSidebar = uses
            // Settings follow the layout: their page beside the sidebar,
            // the panel beside Library with the tab bar.
            if uses, router.showSettings {
                router.showSettings = false
                router.selectedTab = .settings
            } else if !uses, router.selectedTab == .settings {
                router.selectedTab = .library
                DispatchQueue.main.async { router.showSettings = true }
            }
        }
        .background { if MacApp.isActive { MacWindowConfigurator() } }
        .focusedSceneValue(\.appRouter, router)
        // Workouts from Health, for the Workout Autolist and the assistant.
        .task { await WorkoutListening.sync() }
        .environmentObject(libraryVM)
        .environmentObject(playerVM)
        .environmentObject(router)
        .environmentObject(importService)
        .environment(\.appServicesStorage, AppServices(libraryVM: libraryVM, playerVM: playerVM, router: router, importService: importService))
        .tint(appTint == .infused ? infused.color : appTint.color)
        .onChange(of: appearanceRawValue, initial: true) { old, new in AppAppearance.apply(animated: old != new) }
    }

    /// A tab's page, with the real size class back (the tab view itself
    /// reads compact).
    private func tabContent(_ tab: AppTab) -> some View {
        Group {
            if tab == .assistant {
                AssistantTabPage(bottomInset: playerRoom)
            } else if tab == .settings {
                SettingsTabPage()
            } else {
                tabRoot(tab)
            }
        }
        .environment(\.horizontalSizeClass, sizeClass)
        .overlay(alignment: .bottom) {
            if showsPagePlayerBar {
                MacPlayerBar(isActive: router.selectedTab == tab)
                    .padding(.horizontal, MacPlayerBar.margin + 8)
                    .padding(.bottom, MacPlayerBar.margin)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.35), value: showsPagePlayerBar)
    }

    @ViewBuilder
    private func tabRoot(_ tab: AppTab) -> some View {
        LibraryNavigationStack(tab: tab) {
            switch tab {
            case .library:
                LibraryView()
            case .search:
                SearchView()
            case .games:
                GamesTabView()
            case .stats:
                StatsView()
            default:
                if let route = tab.rootRoute {
                    LibraryDestinationView(route: route)
                }
            }
        }
    }

    /// Starts a game, closing Settings first.
    private func launch(_ game: GameLaunch) {
        let hadSettings = router.showSettings
        router.showSettings = false
        Task {
            if hadSettings { try? await Task.sleep(for: .milliseconds(450)) }
            switch game {
            case let .coversSnake(title, songs):
                libraryVM.presentCoversSnake(title: title, songs: songs)
            case let .guessLyrics(songs):
                libraryVM.presentGuessLyrics(songs: songs)
            case let .whatSong(songs, duration, difficulty):
                libraryVM.presentWhatSong(songs: songs, snippetDuration: duration, difficulty: difficulty)
            case let .whoSings(songs, difficulty):
                libraryVM.presentWhoSings(songs: songs, difficulty: difficulty)
            }
        }
    }

    private func handleWidgetURL(_ url: URL) {
        guard url.scheme?.lowercased() == "lrcplayer" else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        switch url.host?.lowercased() {
        case "widget":
            guard let zone = query.first(where: { $0.name == "zone" })?.value.flatMap(WidgetTapZone.init(rawValue:)) else { return }
            perform(zone.action)
        // Links from widgets rendered before the tap actions became settings.
        case "player":
            perform(query.first(where: { $0.name == "lyrics" })?.value == "1" ? .lyrics : .player)
        case "collection":
            perform(.collection)
        // A Program's tile on the Programs widget: its editor, as in the app.
        case "program":
            let id = query.first(where: { $0.name == "id" })?.value.flatMap(UUID.init(uuidString:))
            let program = id.flatMap { ProgramStore.shared.program(withID: $0) }
            let isNew = query.first(where: { $0.name == "new" })?.value == "1"
            guard program != nil || isNew else { return }
            if playerVM.showPlayer { playerVM.dismissPlayer() }
            router.openPlaylists()
            // Once the page is up: its sheet presents the editor.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if let program { ProgramStore.shared.edit(program) } else { ProgramStore.shared.newProgram() }
            }
        default:
            break
        }
    }

    private func perform(_ action: NowPlayingTapAction) {
        guard let song = playerVM.currentSong else { return }
        switch action {
        case .lyrics, .player:
            playerVM.showsQueue = false
            playerVM.showLyrics = action == .lyrics && (playerVM.currentLyrics?.hasTimedLyrics == true || playerVM.currentSongHasLRC)
            playerVM.showPlayer = true
        case .collection, .album:
            let route = action == .collection
                ? libraryVM.collectionRoute(for: song, queue: playerVM.queue)
                : libraryVM.album(containing: song).map { LibraryRoute.album($0.id) }
            guard let route else { return }
            playerVM.dismissPlayer()
            router.openInLibrary(route)
        case .app:
            break
        }
    }
}

// MARK: - File importer

private struct LibraryFileImporter: ViewModifier {
    let isActive: Bool
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @EnvironmentObject private var importService: FileImportService
    /// The picker's dismissal can clear `router.importer` before the result
    /// arrives: the kind is kept here for it.
    @State private var kind: AppRouter.ImporterKind?

    func body(content: Content) -> some View {
        content
        .onChange(of: router.importer) { _, new in if let new { kind = new } }
        .fileImporter(
            isPresented: Binding(
                get: { isActive && router.importer != nil },
                set: { if !$0 { router.importer = nil } }
            ),
            allowedContentTypes: contentTypes,
            allowsMultipleSelection: router.importer == .audio
        ) { result in
            let kind = router.importer ?? kind
            router.importer = nil
            self.kind = nil
            guard case let .success(urls) = result, !urls.isEmpty else {
                if kind == .lyricsFile { libraryVM.songPendingLRCAssociation = nil }
                return
            }
            switch kind {
            case .audio:
                Task { await importService.importFiles(urls) }
            case .lyricsFolder:
                libraryVM.selectLyricsFolder(urls[0])
            case .lyricsFile:
                libraryVM.associateSelectedLyrics(urls[0])
            case .video:
                // Once the picker is gone.
                let url = urls[0]
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    router.videoImport = VideoImportRequest(source: .file(url))
                }
            case nil:
                break
            }
        }
    }

    private var contentTypes: [UTType] {
        switch router.importer {
        case .audio: FileImportService.importableContentTypes
        case .lyricsFolder: [.folder]
        case .lyricsFile: [UTType(filenameExtension: "lrc") ?? .plainText, .plainText]
        case .video: [.movie]
        // Never presented without a kind; SwiftUI still warns on an empty list.
        case nil: [.item]
        }
    }
}

extension View {
    /// The app's single document picker (one per presentation context: the
    /// player covers the app, so it has its own).
    func libraryFileImporter(isActive: Bool) -> some View {
        modifier(LibraryFileImporter(isActive: isActive))
    }
}

// MARK: - Status toast

/// Small Liquid Glass capsule for long-running work and playback errors.
struct StatusToast: View {
    let message: String?
    let showsProgress: Bool
    /// The player's: its spinner in the cover's colors, like its menus.
    var tint: Color? = nil
    /// A button under the words ("Open in YouTube").
    var actionTitle: String? = nil
    var onAction: () -> Void = {}
    /// Swiped up, it goes.
    var onDismiss: (() -> Void)? = nil
    @State private var drag: CGFloat = 0

    var body: some View {
        Group {
            if let message {
                VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if showsProgress {
                        ProgressView()
                            .controlSize(.small)
                            .tint(tint)
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.yellow)
                    }
                    Text(message)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let actionTitle {
                    Button(actionTitle, systemImage: "play.rectangle", action: onAction)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.glass)
                        .tint(tint)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                // A capsule on one line, rounded corners on more.
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .offset(y: min(0, drag) + max(0, drag) / 6)
                .gesture(DragGesture(minimumDistance: 6)
                    .onChanged { drag = $0.translation.height }
                    .onEnded { value in
                        if value.translation.height < -24 || value.predictedEndTranslation.height < -60 {
                            onDismiss?()
                        }
                        withAnimation(.snappy) { drag = 0 }
                    }, isEnabled: onDismiss != nil)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.35), value: message)
        .animation(.snappy(duration: 0.35), value: actionTitle)
        .allowsHitTesting(onDismiss != nil || actionTitle != nil)
    }
}

// MARK: - Undo

/// A few seconds to take back what was just deleted ("Playlist Deleted ·
/// Undo"), then it goes away on its own. One at a time: the newest wins.
@MainActor
final class UndoCenter: ObservableObject {
    static let shared = UndoCenter()

    struct Offer: Identifiable {
        let id = UUID()
        let message: String
        let undo: @MainActor () -> Void
    }

    @Published private(set) var current: Offer?

    func offer(_ message: String, undo: @escaping @MainActor () -> Void) {
        current = Offer(message: message, undo: undo)
    }

    func undo() {
        guard let offer = current else { return }
        current = nil
        offer.undo()
    }

    func expire(_ id: UUID) {
        if current?.id == id { current = nil }
    }
}

/// The undo offer: a small capsule at the top, like the status toast.
struct UndoBanner: View {
    @ObservedObject private var center = UndoCenter.shared
    @State private var undone = 0

    var body: some View {
        Group {
            if let offer = center.current {
                HStack(spacing: 12) {
                    Text(offer.message)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Button {
                        undone += 1
                        withAnimation(.smooth) { center.undo() }
                    } label: {
                        Text("Undo")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.tint)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.leading, 16)
                .padding(.trailing, 14)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: Capsule())
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: offer.id) {
                    try? await Task.sleep(for: .seconds(6))
                    if !Task.isCancelled { center.expire(offer.id) }
                }
            }
        }
        .animation(.snappy(duration: 0.35), value: center.current?.id)
        .sensoryFeedback(.success, trigger: undone)
    }
}

// MARK: - Resume banner

/// What was playing on another device, offered quietly at the top: the app
/// stays usable, and it goes away on its own.
struct ResumeBanner: View {
    let offer: SyncResumeOffer?
    let resume: (SyncResumeOffer) -> Void
    let dismiss: () -> Void

    var body: some View {
        Group {
            if let offer {
                HStack(spacing: 12) {
                    Image(systemName: Self.symbol(for: offer.deviceName))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Playing on your \(offer.deviceName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(offer.song.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        resume(offer)
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Resume")
                    Button(action: dismiss) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }
                .padding(.leading, 16)
                .padding(.trailing, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: 420)
                .glassEffect(.regular, in: Capsule())
                .padding(.horizontal, 16)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: offer.id) {
                    // Not in the way for long.
                    try? await Task.sleep(for: .seconds(30))
                    if !Task.isCancelled { dismiss() }
                }
            }
        }
        .animation(.snappy(duration: 0.35), value: offer?.id)
        .padding(.top, offer == nil ? 0 : 8)
    }

    private static func symbol(for deviceName: String) -> String {
        switch deviceName {
        case "Mac": "macbook"
        case "iPad": "ipad"
        default: "iphone"
        }
    }
}

/// What the root view shows of the player, published only when it changes.
@MainActor
final class PlayerChrome: ObservableObject {
    @Published private(set) var hasSong = false
    @Published private(set) var showPlayer = false
    @Published private(set) var playbackError: String?

    init(playerVM: PlayerViewModel) {
        hasSong = playerVM.currentSong != nil
        showPlayer = playerVM.showPlayer
        playbackError = playerVM.playbackError
        playerVM.$currentSong.map { $0 != nil }.removeDuplicates().assign(to: &$hasSong)
        playerVM.$showPlayer.removeDuplicates().assign(to: &$showPlayer)
        playerVM.$playbackError.removeDuplicates().assign(to: &$playbackError)
    }
}

/// The Now Playing card, on its own: following the player doesn't rebuild
/// the tab view.
private struct NowPlayingHost: View {
    @ObservedObject var playerVM: PlayerViewModel
    let libraryVM: LibraryViewModel
    let router: AppRouter
    let importService: FileImportService

    var body: some View {
        NowPlayingPresenter(isPresented: $playerVM.showPlayer, artwork: playerVM.currentSong?.artworkSource, showsLyrics: playerVM.showsPanel) {
            PlayerView(playerVM: playerVM, libraryVM: libraryVM, drawsBackground: false)
                .libraryFileImporter(isActive: true)
                .environmentObject(libraryVM)
                .environmentObject(playerVM)
                .environmentObject(router)
                .environmentObject(importService)
                .environment(\.appServicesStorage, AppServices(libraryVM: libraryVM, playerVM: playerVM, router: router, importService: importService))
                .modifier(StoredAppTint())
        } mini: { inline in
            MiniPlayerReplica(inline: inline)
                .environmentObject(libraryVM)
                .environmentObject(playerVM)
                .environmentObject(router)
                .environment(\.appServicesStorage, AppServices(libraryVM: libraryVM, playerVM: playerVM, router: router, importService: importService))
                .modifier(StoredAppTint())
        }
        // The player's window sleeps while it's closed: the clip follows
        // the song from here, so the next opening never finds the last one's.
        .onChange(of: playerVM.currentSong?.id, initial: true) {
            MusicVideoPlayer.shared.setSong(playerVM.currentSong)
        }
    }
}

/// The bar drawn inside the Now Playing card while it grows out of (or back
/// into) the one on screen: the wide bar or the mini player.
private struct MiniPlayerReplica: View {
    let inline: Bool
    @ObservedObject private var state = FloatingMiniPlayerState.shared

    var body: some View {
        if state.usesWideBar && !inline {
            MacPlayerBar(isReplica: true)
        } else {
            MiniPlayerView(replicaInline: inline)
        }
    }
}


/// Settings beside the sidebar (the Mac, an iPad): the panel's navigation
/// stack, as a page.
private struct SettingsTabPage: UIViewControllerRepresentable {
    static let popToRoot = Notification.Name("SettingsTabPage.popToRoot")
    @Environment(\.appServices) private var services

    func makeUIViewController(context: Context) -> SettingsPanelController {
        let controller = SettingsPanelController(services: services)
        context.coordinator.observation = NotificationCenter.default.addObserver(forName: Self.popToRoot, object: nil, queue: .main) { [weak controller] _ in
            MainActor.assumeIsolated { _ = controller?.popToRootViewController(animated: true) }
        }
        return controller
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var observation: NSObjectProtocol?
        deinit { observation.map(NotificationCenter.default.removeObserver) }
    }

    func updateUIViewController(_ controller: SettingsPanelController, context: Context) {}
}
