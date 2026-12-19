import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Imported videos

/// Videos imported by hand (from Photos or Files): kept in the app, they
/// play in place of a YouTube clip, in step with their own sound.
enum LocalMusicVideo {
    static let prefix = "local:"

    static func isLocal(_ id: String?) -> Bool { id?.hasPrefix(prefix) == true }

    static var folder: URL {
        URL.applicationSupportDirectory.appending(path: "MusicVideos/Local", directoryHint: .isDirectory)
    }

    static func fileURL(for id: String) -> URL {
        folder.appending(path: String(id.dropFirst(prefix.count)))
    }

    /// One of its frames: shown while it loads, and in the list of videos.
    static func stillURL(for id: String) -> URL {
        fileURL(for: id).appendingPathExtension("jpg")
    }

    static func exists(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(for: id).path)
    }

    /// The page playing it: the player's own calls (`vp_tick`, `vp_pause`…)
    /// over a plain video element, next to the video (a page can only read
    /// the files of its folder).
    static func pageURL(for id: String, start: Double, load: Int) -> URL? {
        let page = folder.appending(path: "player.html")
        let data = Data(pageHTML.utf8)
        if (try? Data(contentsOf: page)) != data {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: page, options: .atomic)
        }
        var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            .init(name: "v", value: fileURL(for: id).lastPathComponent),
            .init(name: "t", value: String(format: "%.2f", max(0, start))),
            // Always a new page (the same address would only scroll).
            .init(name: "n", value: String(load)),
        ]
        return components?.url
    }

    /// The song's imported video and its frame, gone with it.
    @MainActor
    static func remove(for songID: UUID) {
        guard let id = MusicVideoStore.storedChoice(for: songID)?.videoID, isLocal(id) else { return }
        try? FileManager.default.removeItem(at: fileURL(for: id))
        try? FileManager.default.removeItem(at: stillURL(for: id))
    }

    /// A frame of the video, `maxSide` wide or tall at most.
    nonisolated static func frame(of url: URL, at seconds: Double, maxSide: CGFloat, tolerance: Double = 0.15) async -> UIImage? {
        await frame(of: AVURLAsset(url: url), at: seconds, maxSide: maxSide, tolerance: tolerance)
    }

    nonisolated static func frame(of asset: AVAsset, at seconds: Double, maxSide: CGFloat, tolerance: Double = 0.15) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSide, height: maxSide)
        let slack = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = slack
        generator.requestedTimeToleranceAfter = slack
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        guard let (image, _) = try? await generator.image(at: time) else { return nil }
        return UIImage(cgImage: image)
    }

    private static let pageHTML = """
    <!doctype html><html><head>
    <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
    <style>html,body{margin:0;padding:0;background:#000;overflow:hidden;width:100%;height:100%}video{position:absolute;left:0;top:0;width:100%;height:100%;object-fit:contain;pointer-events:none}</style>
    </head><body><video id="v" muted playsinline preload="auto"></video>
    <script>
    var q = new URLSearchParams(location.search), v = document.getElementById('v'), ready = false, rate = 1;
    function post(m) { try { window.webkit.messageHandlers.video.postMessage(m) } catch (e) {} }
    v.muted = true;
    v.addEventListener('loadedmetadata', function () {
      var t = parseFloat(q.get('t')) || 0;
      if (t > 0 && t < v.duration) v.currentTime = t;
      ready = true;
      post({ type: 'size', width: v.videoWidth, height: v.videoHeight });
      post({ type: 'ready', duration: v.duration });
    });
    v.addEventListener('error', function () { post({ type: 'error', code: 100 }) });
    // Muted for good: the song's own sound is heard.
    v.addEventListener('volumechange', function () { if (!v.muted) v.muted = true });
    v.addEventListener('ratechange', function () { if (Math.abs(v.playbackRate - rate) > 0.001) v.playbackRate = rate });
    v.src = q.get('v');
    // On the device a video loads only once asked to play (its first seek
    // waits for it forever otherwise): asked at once, muted.
    var kick = v.play(); if (kick && kick.catch) kick.catch(function () {});
    // YouTube's states: -1 not started, 0 ended, 1 playing, 2 paused, 3 loading.
    function state() {
      if (!ready) return -1;
      if (v.ended) return 0;
      if (v.paused) return 2;
      return v.seeking || v.readyState < 3 ? 3 : 1;
    }
    function vp_pause() { v.pause() }
    function vp_rate(r) { rate = r; v.playbackRate = r }
    function vp_frames() {}
    function vp_tick(t, play, canSeek, free) {
      if (!ready) return null;
      var s = state(), c = v.currentTime || 0, d = v.duration || 0, seeked = 0;
      if (!v.muted) v.muted = true;
      if (free) return [c, s, 1, 0];
      if (t < 0) {
        if (!v.paused) v.pause();
        if (canSeek && c > 0.5) { v.currentTime = 0; seeked = 1 }
        return [c, s, 0, seeked];
      }
      if (d > 0 && t > d - 0.2) {
        if (!v.paused) v.pause();
        return [c, s, 2, seeked];
      }
      // On the device: a seek lands at once.
      if (canSeek && !v.seeking && Math.abs(c - t) > 0.3) { v.currentTime = t + (play ? 0.05 : 0); seeked = 1 }
      if (play && v.paused) { var p = v.play(); if (p && p.catch) p.catch(function () {}) }
      if (!play && !v.paused) v.pause();
      return [c, s, 1, seeked];
    }
    // Its floating window, asked by the app; its play and pause told back.
    window.vp_pip = function () {
      if (!v.webkitSupportsPresentationMode || !v.webkitSupportsPresentationMode('picture-in-picture')) return;
      v.webkitSetPresentationMode('picture-in-picture');
    };
    function inPip() { return v.webkitPresentationMode === 'picture-in-picture' }
    v.addEventListener('webkitpresentationmodechanged', function () { post({ type: 'pip', on: inPip() }) });
    ['play', 'pause'].forEach(function (name) {
      v.addEventListener(name, function () { if (inPip()) post({ type: 'pipPlay', playing: name === 'play' }) });
    });
    </script>
    </body></html>
    """
}

// MARK: - Import

/// A video to import, picked in Photos or Files.
struct VideoImportRequest: Identifiable {
    enum Source {
        case file(URL)
        case photos(PhotosPickerItem)
    }

    let id = UUID()
    let source: Source
}

/// Photos' picker for a video, then the import itself (from the root view).
struct VideoImportPresenter: ViewModifier {
    @ObservedObject var router: AppRouter
    let libraryVM: LibraryViewModel
    @State private var picked: PhotosPickerItem?

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $router.picksVideoFromPhotos, selection: $picked, matching: .videos, preferredItemEncoding: .current)
            .onChange(of: picked) { _, item in
                guard let item else { return }
                picked = nil
                // Once the picker is gone.
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    router.videoImport = VideoImportRequest(source: .photos(item))
                }
            }
            .sheet(item: $router.videoImport) { request in
                VideoImportView(request: request)
                    .environmentObject(libraryVM)
            }
    }
}

/// A movie handed over by Photos, copied where the import can read it
/// (Photos' own copy goes away once handed over).
private struct PickedMovie: Transferable {
    let url: URL
    /// Its name in Photos, when it has a real one (not "IMG_1234").
    var name: String?

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let name = received.file.deletingPathExtension().lastPathComponent
            let isCameraName = name.wholeMatch(of: /(?i)(img|vid|mov|mvi|dsc|pxl|rpreplay|trim)[_\-. ]?[\w\-. ]*/) != nil
                || name.wholeMatch(of: /[0-9A-Fa-f\-]{20,}/) != nil
            return PickedMovie(url: try VideoImportView.stagingCopy(of: received.file), name: isCameraName ? nil : name)
        }
    }
}

private enum VideoImportError: LocalizedError {
    case unreadable
    case noPicture
    case noSound

    var errorDescription: String? {
        switch self {
        case .unreadable: String(localized: "VibePod can’t read this video.")
        case .noPicture: String(localized: "This file has no picture.")
        case .noSound: String(localized: "This video has no sound.")
        }
    }
}

/// A video of yours made a song: its sound joins the library, and the
/// video plays with it as its clip. The cover is a square of one of its
/// moments, an image of yours, or one of the artist's covers on Spotify.
struct VideoImportView: View {
    let request: VideoImportRequest
    @EnvironmentObject private var libraryVM: LibraryViewModel
    @Environment(\.dismiss) private var dismiss

    private enum Phase: Equatable {
        case loading
        case ready
        case failed(String)
    }

    private enum Cover: Equatable {
        case video
        case image(Data)
        case release(SpotifyRelease)
    }

    private enum SpotifyPhase: Equatable {
        case idle
        case loading
        case loaded
        case noArtist
        case failed
    }

    @State private var phase = Phase.loading
    /// The video's copy, until it's kept.
    @State private var videoURL: URL?
    @State private var duration: Double = 0
    @State private var aspect: Double = 16 / 9
    @State private var moment: Double = 0
    @State private var frame: UIImage?
    @State private var frameTask: Task<Void, Never>?
    /// The moment to draw next (and whether sharp), while one is drawn.
    @State private var wantedFrame: (time: Double, sharp: Bool)?
    @State private var isScrubbing = false
    /// The video, opened once for all its frames.
    @State private var asset: AVURLAsset?
    /// Where the square sits along the frame's long side, 0 to 1.
    @State private var cropPosition: CGFloat = 0.5
    @State private var cover = Cover.video
    @State private var chosenImage: UIImage?
    @State private var title = ""
    @State private var artist = ""
    @State private var album = ""
    @State private var showsPhotos = false
    @State private var showsFiles = false
    @State private var showsArtistSearch = false
    @State private var spotifyArtist: SpotifyArtist?
    /// Picked in the search: the artist typed no longer replaces it.
    @State private var artistPickedByHand = false
    @State private var releases: [SpotifyRelease] = []
    @State private var spotifyPhase = SpotifyPhase.idle
    @State private var isSaving = false
    @State private var saveError: String?
    @State private var isSaved = false
    private enum Field: Hashable {
        case title, artist, album
    }

    @FocusState private var focused: Field?

    private var canSave: Bool {
        phase == .ready && !isSaving && !title.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                switch phase {
                case .loading:
                    ProgressView("Preparing the Video…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case let .failed(message):
                    ContentUnavailableView(message, systemImage: "film")
                case .ready:
                    content
                }
            }
            .navigationTitle("Import Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("Add", systemImage: "checkmark", action: save)
                            .disabled(!canSave)
                    }
                }
            }
            .navigationDestination(isPresented: $showsArtistSearch) {
                SpotifyArtistSearch(initialTerm: spotifyArtist?.name ?? artist) { picked in
                    showsArtistSearch = false
                    artistPickedByHand = true
                    guard picked != spotifyArtist else { return }
                    spotifyArtist = picked
                    Task { await loadReleases() }
                }
            }
            .fullScreenCover(isPresented: $showsPhotos) {
                CroppingPhotoPicker { image in choose(image) }
                    .ignoresSafeArea()
            }
            .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.image]) { result in
                guard case let .success(url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
                    choose(image)
                }
            }
            .alert("The video couldn’t be imported.", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
            .sensoryFeedback(.selection, trigger: cover)
            .task { await prepare() }
            .task(id: artist) { await artistChanged() }
            .onChange(of: moment) { _, _ in requestFrame(sharp: !isScrubbing) }
            .onDisappear {
                // Left without adding it: its copy goes.
                if !isSaved, let videoURL { try? FileManager.default.removeItem(at: videoURL) }
            }
        }
        // Once loaded, closed only with its button: nothing chosen is lost
        // to a swipe.
        .interactiveDismissDisabled(phase == .ready || isSaving)
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: 28) {
                coverArea
                sourceButtons
                fields
                spotifySection
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: Cover

    @ViewBuilder
    private var coverArea: some View {
        switch cover {
        case .video:
            VStack(spacing: 12) {
                VideoFrameCropper(image: frame, aspect: aspect, position: $cropPosition)
                VStack(spacing: 4) {
                    HStack {
                        Text("Moment")
                        Spacer()
                        Text(Duration.seconds(moment).formatted(.time(pattern: .minuteSecond)))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline.weight(.medium))
                    Slider(value: $moment, in: 0...max(duration, 0.1)) { editing in
                        isScrubbing = editing
                        if !editing { requestFrame(sharp: true) }
                    }
                }
                Text("Drag the square to frame the cover, and the slider to choose the moment.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .transition(.opacity)
        case .image, .release:
            Group {
                if case let .release(release) = cover {
                    RemoteCover(url: release.coverURL, pixels: 900)
                } else if let chosenImage {
                    Image(uiImage: chosenImage).resizable().scaledToFill()
                }
            }
            .frame(width: 220, height: 220)
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 18, y: 10)
            .id(coverKey)
            .frame(maxWidth: .infinity)
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
        }
    }

    private var coverKey: String {
        switch cover {
        case .video: "video"
        case let .image(data): "image-\(data.count)"
        case let .release(release): release.uri
        }
    }

    private var sourceButtons: some View {
        HStack(spacing: 12) {
            sourceButton("Video", systemImage: "film", isChosen: cover == .video) {
                withAnimation(.smooth(duration: 0.35)) { cover = .video }
            }
            sourceButton("Photos", systemImage: "photo.on.rectangle") { showsPhotos = true }
            sourceButton("Files", systemImage: "folder") { showsFiles = true }
        }
        .controlSize(.large)
    }

    /// As in the album cover picker: the symbol over its name, ringed in
    /// the tint when chosen.
    private func sourceButton(_ title: LocalizedStringKey, systemImage: String, isChosen: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .frame(height: 24)
                Text(title)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.roundedRectangle(radius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.tint, lineWidth: isChosen ? 2.5 : 0)
        }
    }

    private func choose(_ image: UIImage) {
        guard let data = SongEditorView.squareJPEG(image, maxSide: 1400), let square = UIImage(data: data) else { return }
        chosenImage = square
        withAnimation(.smooth(duration: 0.35)) { cover = .image(data) }
    }

    // MARK: Fields

    private var fields: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                field("Title", text: $title, prompt: Text("Title"), field: .title, next: .artist)
                Divider().padding(.leading, 16)
                field("Artist", text: $artist, prompt: Text("Artist"), field: .artist, next: .album)
                Divider().padding(.leading, 16)
                field("Album", text: $album, prompt: Text(title.isEmpty ? String(localized: "Album") : title), field: .album, next: nil)
            }
            .background(.background.secondary, in: .rect(cornerRadius: 22, style: .continuous))
            Text("Its sound becomes a song of your library, and the video plays with it as its music video.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
    }

    private func field(_ label: LocalizedStringKey, text: Binding<String>, prompt: Text, field: Field, next: Field?) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            TextField(label, text: text, prompt: prompt)
                .focused($focused, equals: field)
                .submitLabel(next == nil ? .done : .next)
                .onSubmit { focused = next }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
    }

    // MARK: Spotify

    private var spotifySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("On Spotify")
                    .font(.title3.bold())
                Spacer()
                Button {
                    showsArtistSearch = true
                } label: {
                    HStack(spacing: 4) {
                        Text(spotifyArtist?.name ?? String(localized: "Choose Artist"))
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
            }

            switch spotifyPhase {
            case .idle:
                note("Type the artist to see their covers on Spotify.", action: "Search an Artist") { showsArtistSearch = true }
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 160)
            case .noArtist:
                note("No artist with this name on Spotify.", action: "Search an Artist") { showsArtistSearch = true }
            case .failed:
                note("Spotify can't be reached.", action: "Try Again") { Task { await loadReleases() } }
            case .loaded where releases.isEmpty:
                note("No releases for this artist.", action: "Search an Artist") { showsArtistSearch = true }
            case .loaded:
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100, maximum: 180), spacing: 14, alignment: .top)], spacing: 18) {
                    ForEach(releases) { release in
                        releaseCell(release)
                    }
                }
            }
        }
        .animation(.smooth(duration: 0.3), value: spotifyPhase)
    }

    private func releaseCell(_ release: SpotifyRelease) -> some View {
        let isChosen = cover == .release(release)
        return Button {
            withAnimation(.smooth(duration: 0.35)) { cover = isChosen ? .video : .release(release) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                RemoteCover(url: release.thumbnailURL, pixels: 360)
                    .aspectRatio(1, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.tint, lineWidth: isChosen ? 3 : 0)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if isChosen {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title2)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .tint)
                                .padding(6)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                VStack(alignment: .leading, spacing: 1) {
                    Text(release.name)
                        .font(.footnote.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let year = release.year {
                        Text(String(year))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func note(_ text: LocalizedStringKey, action: LocalizedStringKey, perform: @escaping () -> Void) -> some View {
        VStack(spacing: 12) {
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(action, action: perform)
                .buttonStyle(.glass)
        }
        .frame(maxWidth: .infinity, minHeight: 140)
    }

    /// The artist typed, found on Spotify once the typing pauses.
    private func artistChanged() async {
        guard phase == .ready, !artistPickedByHand else { return }
        let name = artist.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            spotifyArtist = nil
            releases = []
            spotifyPhase = .idle
            return
        }
        try? await Task.sleep(for: .milliseconds(700))
        guard !Task.isCancelled else { return }
        spotifyPhase = .loading
        do {
            let found = try await SpotifyCatalog.searchArtists(name)
            guard !Task.isCancelled else { return }
            let key = SpotifyArtistSearch.key(name)
            spotifyArtist = found.first { SpotifyArtistSearch.key($0.name) == key } ?? found.first
            guard spotifyArtist != nil else {
                spotifyPhase = .noArtist
                return
            }
            await loadReleases()
        } catch {
            if !Task.isCancelled { spotifyPhase = .failed }
        }
    }

    /// Releases named like the title first: likely the one wanted.
    private func loadReleases() async {
        guard let spotifyArtist else { return }
        spotifyPhase = .loading
        do {
            let all = try await SpotifyCatalog.releases(of: spotifyArtist)
            guard spotifyArtist == self.spotifyArtist else { return }
            let wanted = SpotifyArtistSearch.key(album.isEmpty ? title : album)
            let matching = all.filter { release in
                let name = SpotifyArtistSearch.key(release.name)
                return !wanted.isEmpty && (name == wanted || name.hasPrefix(wanted) || wanted.hasPrefix(name))
            }
            releases = matching + all.filter { !matching.contains($0) }
            if case .release = cover { cover = .video }
            spotifyPhase = .loaded
        } catch {
            spotifyPhase = .failed
        }
    }

    // MARK: Loading

    /// Its copy, its length and shape, its tags, and a first frame.
    private func prepare() async {
        guard phase == .loading, videoURL == nil else { return }
        do {
            let url: URL
            var name: String?
            switch request.source {
            case let .file(picked):
                name = picked.deletingPathExtension().lastPathComponent
                url = try await Task.detached(priority: .userInitiated) { try Self.stagingCopy(of: picked, scoped: true) }.value
            case let .photos(item):
                guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { throw VideoImportError.unreadable }
                url = movie.url
                name = movie.name
            }
            videoURL = url
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoImportError.noPicture }
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else { throw VideoImportError.noSound }
            let seconds = try await asset.load(.duration).seconds
            guard seconds.isFinite, seconds > 0 else { throw VideoImportError.unreadable }
            let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
            let shown = CGRect(origin: .zero, size: size).applying(transform)
            if shown.width > 0, shown.height > 0 { aspect = abs(shown.width / shown.height) }
            duration = seconds
            // Past a title card, never far in.
            moment = min(seconds * 0.3, 45)
            let tags = await LibraryService.readMetadata(from: url, includeArtwork: false)
            title = tags.title ?? name ?? ""
            artist = tags.artist ?? ""
            album = tags.album ?? ""
            await loadFrame()
            phase = .ready
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? String(localized: "VibePod can’t read this video."))
        }
    }

    private func loadFrame() async {
        guard let videoURL else { return }
        let asset = asset ?? AVURLAsset(url: videoURL)
        self.asset = asset
        let image = await LocalMusicVideo.frame(of: asset, at: moment, maxSide: 1280)
        guard !Task.isCancelled, let image else { return }
        frame = image
    }

    /// The frame follows the slider as it moves: one drawn at a time, the
    /// latest moment next (lighter while it moves, sharp once let go).
    private func requestFrame(sharp: Bool) {
        wantedFrame = (moment, sharp)
        guard frameTask == nil else { return }
        frameTask = Task {
            while let wanted = wantedFrame {
                wantedFrame = nil
                guard let videoURL else { break }
                let asset = asset ?? AVURLAsset(url: videoURL)
                self.asset = asset
                let image = await LocalMusicVideo.frame(of: asset, at: wanted.time,
                                                        maxSide: wanted.sharp ? 1280 : 720,
                                                        tolerance: wanted.sharp ? 0.15 : 0.5)
                if let image { frame = image }
            }
            frameTask = nil
        }
    }

    /// A copy of the picked video, out of its owner's reach.
    nonisolated static func stagingCopy(of url: URL, scoped: Bool = false) throws -> URL {
        let access = scoped && url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoImport", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension.lowercased()
        let copy = folder.appending(path: "\(UUID().uuidString).\(ext)")
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    // MARK: Saving

    private func save() {
        guard canSave, let videoURL else { return }
        isSaving = true
        focused = nil
        let title = title.trimmingCharacters(in: .whitespaces)
        let artist = artist.trimmingCharacters(in: .whitespaces)
        let album = album.trimmingCharacters(in: .whitespaces)
        let library = libraryVM.libraryService
        Task {
            let id = LocalMusicVideo.prefix + UUID().uuidString + "." + (videoURL.pathExtension.isEmpty ? "mov" : videoURL.pathExtension)
            let kept = LocalMusicVideo.fileURL(for: id)
            do {
                let artwork = await coverJPEG()
                try FileManager.default.createDirectory(at: LocalMusicVideo.folder, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: videoURL, to: kept)
                self.videoURL = kept
                self.asset = nil
                if let still = await LocalMusicVideo.frame(of: kept, at: moment, maxSide: 640),
                   let data = still.jpegData(compressionQuality: 0.8) {
                    try? data.write(to: LocalMusicVideo.stillURL(for: id))
                }
                let sound = try await Self.exportSound(of: kept, title: title, artist: artist, album: album.isEmpty ? title : album, artwork: artwork)
                defer { try? FileManager.default.removeItem(at: sound) }
                let file = try FileImportService.placeFile(sound, in: library.musicDirectory)
                guard let song = await library.createSongFromFile(url: file) else { throw VideoImportError.unreadable }
                library.addSong(song)
                var choice = MusicVideoChoice()
                choice.isOn = true
                choice.videoID = id
                choice.offset = 0
                choice.hasOutro = false
                choice.isKept = true
                choice.candidates = [MusicVideoCandidate(id: id, title: title, channel: artist, duration: duration, aspect: aspect, views: 0, score: 100)]
                MusicVideoStore.setChoice(choice, for: song.id)
                isSaved = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                dismiss()
            } catch {
                // Kept for another try.
                try? FileManager.default.removeItem(at: LocalMusicVideo.stillURL(for: id))
                isSaving = false
                saveError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// The cover chosen, as a square JPEG.
    private func coverJPEG() async -> Data? {
        switch cover {
        case let .image(data):
            return data
        case let .release(release):
            return (try? await SpotifyCatalog.coverData(for: release))
                .flatMap(UIImage.init(data:))
                .flatMap { SongEditorView.squareJPEG($0, maxSide: 1400) }
        case .video:
            // The moment again, at full size.
            guard let videoURL, let full = await LocalMusicVideo.frame(of: videoURL, at: moment, maxSide: 4096, tolerance: 0.15) ?? frame,
                  let cg = full.cgImage else { return nil }
            let width = CGFloat(cg.width), height = CGFloat(cg.height), side = min(width, height)
            let rect = width >= height
                ? CGRect(x: (width - side) * cropPosition, y: 0, width: side, height: side)
                : CGRect(x: 0, y: (height - side) * cropPosition, width: side, height: side)
            guard let square = cg.cropping(to: rect.integral) else { return nil }
            return SongEditorView.squareJPEG(UIImage(cgImage: square), maxSide: 1400)
        }
    }

    /// The video's sound alone, tagged, as an AAC file.
    nonisolated private static func exportSound(of url: URL, title: String, artist: String, album: String, artwork: Data?) async throws -> URL {
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetAppleM4A) else {
            throw VideoImportError.noSound
        }
        var items: [AVMetadataItem] = []
        func add(_ identifier: AVMetadataIdentifier, _ value: any NSCopying & NSObjectProtocol, dataType: String? = nil) {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value
            if let dataType { item.dataType = dataType }
            items.append(item)
        }
        add(.iTunesMetadataSongName, title as NSString)
        if !artist.isEmpty { add(.iTunesMetadataArtist, artist as NSString) }
        add(.iTunesMetadataAlbum, album as NSString)
        if let artwork { add(.iTunesMetadataCoverArt, artwork as NSData, dataType: kCMMetadataBaseDataType_JPEG as String) }
        session.metadata = items
        let folder = FileManager.default.temporaryDirectory.appending(path: "VideoImport", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = [artist, title].filter { !$0.isEmpty }.joined(separator: " - ")
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined(separator: " ")
        let output = folder.appending(path: "\(name.isEmpty ? "Video" : name).m4a")
        try? FileManager.default.removeItem(at: output)
        try await session.export(to: output, as: .m4a)
        return output
    }
}

/// A frame of the video with the square kept for the cover, moved along
/// the frame's long side.
private struct VideoFrameCropper: View {
    let image: UIImage?
    let aspect: Double
    @Binding var position: CGFloat
    @State private var dragStart: CGFloat?

    var body: some View {
        Color.black
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                }
            }
            .overlay {
                GeometryReader { proxy in
                    square(in: proxy.size)
                }
            }
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: 380)
    }

    private func square(in size: CGSize) -> some View {
        let wide = size.width >= size.height
        let side = min(size.width, size.height)
        let travel = (wide ? size.width : size.height) - side
        let origin = wide ? CGPoint(x: travel * position, y: 0) : CGPoint(x: 0, y: travel * position)
        let rect = CGRect(origin: origin, size: CGSize(width: side, height: side))
        return ZStack {
            // Outside the square, dimmed.
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(rect)
            }
            .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
            // Its thirds, as in Photos' crop.
            Path { path in
                for third in [1.0 / 3, 2.0 / 3] {
                    path.move(to: CGPoint(x: rect.minX + side * third, y: rect.minY))
                    path.addLine(to: CGPoint(x: rect.minX + side * third, y: rect.maxY))
                    path.move(to: CGPoint(x: rect.minX, y: rect.minY + side * third))
                    path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + side * third))
                }
            }
            .stroke(.white.opacity(0.35), lineWidth: 0.5)
            Rectangle()
                .strokeBorder(.white, lineWidth: 2)
                .frame(width: side, height: side)
                .position(x: rect.midX, y: rect.midY)
        }
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard travel > 0 else { return }
                    let start = dragStart ?? position
                    if dragStart == nil { dragStart = position }
                    let moved = (wide ? value.translation.width : value.translation.height) / travel
                    position = min(max(start + moved, 0), 1)
                }
                .onEnded { _ in dragStart = nil }
        )
        .animation(nil, value: position)
    }
}
