import UIKit
import UIKit.UIGestureRecognizerSubclass
import AVFoundation
import Combine
import SwiftUI
import TipKit
import WebKit
import AVKit
import Security

/// The current song's motion artwork, looping silently behind the player.
/// Apple's videos are 3:4 at most: upright, the video is shown whole across
/// the top, uncropped, and melts into a blurred copy of itself that fills
/// the rest of the screen. Shades at the top and bottom keep the status bar
/// and controls readable on light videos; under the lyrics it dims.
final class MotionArtworkView: UIView {
    private struct Slot {
        let player: AVQueuePlayer
        let looper: AVPlayerLooper
        let layer: AVPlayerLayer
        /// The same video, filling the screen under the blur.
        let fill: AVPlayerLayer
        let video: MotionArtworkVideo
        var readiness: NSKeyValueObservation?
    }

    /// Everything below, faded out as one under the lyrics when the
    /// classic background is preferred there.
    private let content = UIView()
    private let fillContainer = UIView()
    private let fillBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let videoContainer = UIView()
    private let videoMask = CAGradientLayer()
    private let shadeView = UIView()
    private let shade = CAGradientLayer()
    private let dimView = UIView()
    /// Under the lyrics the video blurs as well as darkens, like Music's.
    private let blurView = UIVisualEffectView(effect: nil)
    private var slot: Slot?
    /// Full-Screen Artwork without a video: the cover in the video's place.
    private let stillView = UIImageView()
    private let stillFill = UIImageView()
    private var showsStill: Bool { slot == nil && stillView.image != nil }
    /// The scene's turn, known as the rotation starts rather than once
    /// the player has laid itself out again.
    private var geometryObservation: NSKeyValueObservation?
    private var cancellables = Set<AnyCancellable>()
    private let state = MotionArtworkState.shared

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        addSubview(content)
        content.addSubview(fillContainer)
        fillBlur.alpha = 0
        content.addSubview(fillBlur)
        content.addSubview(videoContainer)
        for view in [stillView, stillFill] {
            view.contentMode = .scaleAspectFill
            view.clipsToBounds = true
            view.alpha = 0
        }
        fillContainer.addSubview(stillFill)
        videoContainer.addSubview(stillView)
        videoMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        videoMask.locations = [0, 0.72, 1]
        // Status bar at the top, title and controls in the lower half.
        shade.colors = [0.32, 0, 0, 0.3, 0.6].map { UIColor.black.withAlphaComponent($0).cgColor }
        shade.locations = [0, 0.16, 0.45, 0.72, 1]
        shade.opacity = 0
        shadeView.layer.addSublayer(shade)
        content.addSubview(shadeView)
        dimView.backgroundColor = .black
        dimView.alpha = 0
        content.addSubview(blurView)
        content.addSubview(dimView)

        state.$video.removeDuplicates()
            .sink { [weak self] video in self?.show(video) }
            .store(in: &cancellables)
        state.$still.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] image in self?.showStill(image) }
            .store(in: &cancellables)
        // `@Published` sends before the property changes: read it after.
        state.$isPlaying.combineLatest(state.$isDimmed).removeDuplicates { $0 == $1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updatePlayback() }
            .store(in: &cancellables)
        // Landscape keeps the classic background: the video fades out.
        state.$isLandscape.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] landscape in
                guard let self else { return }
                UIView.animate(withDuration: 0.3) { self.alpha = landscape ? 0 : 1 }
                self.updatePlayback()
            }
            .store(in: &cancellables)
        state.$isDimmed.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateDim(animated: true) }
            .store(in: &cancellables)
        // The device turns a moment before the interface does: upright
        // again, the video starts coming back right away.
        NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)
            .sink { [weak self] _ in
                guard let self, self.window != nil, UIDevice.current.orientation == .portrait else { return }
                if self.state.isLandscape { self.state.isLandscape = false }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.slot?.player.pause() }
            .store(in: &cancellables)
        // Back from the lock screen the video can stay on its last frame:
        // it's started again from where it was.
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.resumeAfterBackground() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePlayback()
                self?.updateDim(animated: true)
            }
            .store(in: &cancellables)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Laid out at the new size as the rotation starts: the video comes
        // back with the cover gone, not after.
        if bounds.width > 0, (bounds.width > bounds.height) != state.isLandscape {
            let landscape = bounds.width > bounds.height
            DispatchQueue.main.async { [state] in
                if state.isLandscape != landscape { state.isLandscape = landscape }
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = bounds
        dimView.frame = bounds
        blurView.frame = bounds
        fillContainer.frame = bounds
        fillBlur.frame = bounds
        shadeView.frame = bounds
        shade.frame = bounds
        slot?.fill.frame = bounds
        // Whole across the width; where that's taller than the screen (a
        // wide one), it covers it instead.
        let aspect = max(slot?.video.aspect ?? (stillView.image != nil ? 1 : 0.75), 0.3)
        let height = bounds.width / aspect
        // The still sits under the status bar, melting into the blur above.
        let top = showsStill ? (window?.safeAreaInsets.top ?? 0) : 0
        if showsStill {
            // Long eased fades both ways: no visible edge against the blur.
            let ease: (Double) -> Double = { $0 * $0 * (3 - 2 * $0) }
            let steps = (0...8).map { Double($0) / 8 }
            let top = steps.map { (location: 0.26 * $0, alpha: ease($0)) }
            let bottom = steps.map { (location: 0.5 + 0.5 * $0, alpha: ease(1 - $0)) }
            videoMask.colors = (top + bottom).map { UIColor.black.withAlphaComponent($0.alpha).cgColor }
            videoMask.locations = (top + bottom).map { NSNumber(value: $0.location) }
        } else {
            videoMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
            videoMask.locations = [0, 0.72, 1]
        }
        if height + top < bounds.height - 1 {
            videoContainer.frame = CGRect(x: 0, y: top, width: bounds.width, height: height)
            videoMask.frame = videoContainer.bounds
            videoContainer.layer.mask = videoMask
        } else {
            videoContainer.frame = bounds
            videoContainer.layer.mask = nil
        }
        slot?.layer.frame = videoContainer.bounds
        stillView.frame = videoContainer.bounds
        stillFill.frame = bounds
        CATransaction.commit()
        updateDim(animated: true)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        geometryObservation = window?.windowScene?.observe(\.effectiveGeometry, options: [.initial, .new]) { @Sendable [weak self] scene, _ in
            Task { @MainActor in
                guard let self else { return }
                let landscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
                if landscape != self.state.isLandscape { self.state.isLandscape = landscape }
            }
        }
        updatePlayback()
    }

    private func showStill(_ image: UIImage?) {
        if let image {
            stillView.image = image
            stillFill.image = image
        }
        updateStillAlpha(clearing: image == nil)
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// The still shows only while no video does.
    private func updateStillAlpha(clearing: Bool = false) {
        let alpha: CGFloat = slot == nil && !clearing && stillView.image != nil ? 1 : 0
        UIView.animate(withDuration: 0.4, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            self.stillView.alpha = alpha
            self.stillFill.alpha = alpha
        } completion: { _ in
            if clearing, self.state.still == nil {
                self.stillView.image = nil
                self.stillFill.image = nil
                self.updateDim(animated: true)
            }
        }
        updateDim(animated: true)
    }

    private func show(_ video: MotionArtworkVideo?) {
        guard video != slot?.video else { return }
        if let old = slot {
            slot = nil
            old.readiness?.invalidate()
            CATransaction.begin()
            if video == nil {
                // Nothing replaces it: no lingering fade over the next cover.
                CATransaction.setDisableActions(true)
                for layer in [old.layer, old.fill] {
                    layer.removeAllAnimations()
                    layer.opacity = 0
                    layer.removeFromSuperlayer()
                }
                old.player.pause()
                CATransaction.commit()
                updateStillAlpha(); updateDim(animated: true)
                return
            }
            CATransaction.setCompletionBlock {
                old.player.pause()
                old.layer.removeFromSuperlayer()
                old.fill.removeFromSuperlayer()
            }
            for layer in [old.layer, old.fill] {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
                fade.toValue = 0
                fade.duration = 0.4
                layer.add(fade, forKey: "fade")
                layer.opacity = 0
            }
            CATransaction.commit()
        }
        guard let video else { updateStillAlpha(); updateDim(animated: true); return }

        let item = AVPlayerItem(url: video.url)
        // No more pixels than the screen shows.
        let scale = window?.screen.scale ?? 3
        item.preferredMaximumResolution = CGSize(width: max(bounds.width, bounds.height) * scale, height: max(bounds.width, bounds.height) * scale)
        let player = AVQueuePlayer()
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        let looper = AVPlayerLooper(player: player, templateItem: item)
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        layer.opacity = 0
        videoContainer.layer.addSublayer(layer)
        let fill = AVPlayerLayer(player: player)
        fill.videoGravity = .resizeAspectFill
        fill.opacity = 0
        fillContainer.layer.addSublayer(fill)

        var slot = Slot(player: player, looper: looper, layer: layer, fill: fill, video: video)
        let url = video.url
        slot.readiness = layer.observe(\.isReadyForDisplay, options: [.new]) { @Sendable [weak self] _, _ in
            Task { @MainActor in
                guard let self, let slot = self.slot, slot.video.url == url,
                      slot.layer.isReadyForDisplay, slot.layer.opacity == 0 else { return }
                for layer in [slot.layer, slot.fill] {
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0
                    fade.toValue = 1
                    fade.duration = 0.6
                    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    layer.add(fade, forKey: "fade")
                    layer.opacity = 1
                }
                self.updateDim(animated: true)
                self.state.noteReady(true, for: url)
            }
        }
        self.slot = slot
        updateStillAlpha()
        setNeedsLayout()
        layoutIfNeeded()
        updatePlayback()
    }

    /// Plays along with the music (or on through a pause, the default),
    /// only while on screen.
    private func updatePlayback() {
        guard let player = slot?.player else { return }
        let active = window != nil && (state.isPlaying || MotionArtworkService.keepsPlaying)
            && !state.isLandscape && !showsClassic && UIApplication.shared.applicationState != .background
        if active {
            if player.timeControlStatus == .paused { player.play() }
        } else {
            player.pause()
        }
    }

    private func resumeAfterBackground() {
        guard let slot else { return }
        // Not unhooking the layers: that blanks them for a frame. A nudge
        // to the current time unsticks a looper frozen mid-item.
        slot.player.seek(to: slot.player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.updatePlayback() }
        }
    }

    /// The thinnest dark material: blurred, barely tinted.
    private func setBlurred(_ blurred: Bool, animated: Bool) {
        guard (blurView.effect != nil) != blurred else { return }
        let effect = blurred ? UIBlurEffect(style: .systemUltraThinMaterialDark) : nil
        guard animated else { blurView.effect = effect; return }
        UIView.animate(withDuration: 0.4, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            self.blurView.effect = effect
        }
    }

    /// The lyrics are open and the classic background is preferred there.
    private var showsClassic: Bool {
        state.isDimmed && MotionArtworkService.classicUnderLyrics
    }

    private func updateDim(animated: Bool) {
        // The video fades away like the blur comes in, uncovering the
        // classic colors underneath.
        let contentAlpha: CGFloat = showsClassic ? 0 : 1
        if content.alpha != contentAlpha {
            if animated {
                UIView.animate(withDuration: 0.4, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
                    self.content.alpha = contentAlpha
                }
            } else {
                content.alpha = contentAlpha
            }
        }
        // Under the lyrics, or filling a wide screen behind the controls;
        // only over a video actually showing, never over the plain colors.
        let showing = slot.map { $0.layer.opacity > 0 } ?? (stillView.image != nil && state.still != nil)
        let alpha: CGFloat = showing && state.isDimmed ? 0.3 : 0
        setBlurred(showing && state.isDimmed, animated: animated)
        let shadeOpacity: Float = showing ? 1 : 0
        guard dimView.alpha != alpha || shade.opacity != shadeOpacity else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.5)
        shade.opacity = shadeOpacity
        CATransaction.commit()
        let fillBlurAlpha: CGFloat = showing ? 1 : 0
        if fillBlur.alpha != fillBlurAlpha {
            if animated {
                UIView.animate(withDuration: 0.5) { self.fillBlur.alpha = fillBlurAlpha }
            } else {
                fillBlur.alpha = fillBlurAlpha
            }
        }
        guard animated else { dimView.alpha = alpha; return }
        UIView.animate(withDuration: 0.35, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
            self.dimView.alpha = alpha
        }
    }
}

// MARK: - Music Video (YouTube)

/// The Extras feature: the song's YouTube music video in place of its
/// cover, muted, in time with the song. Searched with the user's own
/// YouTube Data API key, kept in the Keychain on this device only.
/// When a song's video shows without a tap on the cover.
enum MusicVideoAutoMode: String, CaseIterable {
    /// Always the cover first: a tap shows the video.
    case off
    /// Songs that already have their video show it at once.
    case associated
    /// And the full screen player looks one up for every song.
    case always

    static let key = "musicVideoAutoMode"
    static var current: MusicVideoAutoMode {
        UserDefaults.standard.string(forKey: key).flatMap(MusicVideoAutoMode.init) ?? .off
    }
}

/// With a clip over the upright lyrics, the player's controls fold into
/// one row for clips up to this shape, leaving the lyrics more room.
enum MusicVideoCompactControls: String, CaseIterable {
    /// 4:3 clips, and squarer or upright ones.
    case standard
    /// 16:9 ones too.
    case widescreen
    /// Whatever the clip's shape.
    case always

    static let key = "musicVideoCompactControls"
    static let fallback = MusicVideoCompactControls.widescreen

    static var current: MusicVideoCompactControls {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? fallback
    }

    var title: String {
        switch self {
        case .standard: "4:3"
        case .widescreen: String(localized: "4:3 and 16:9")
        case .always: String(localized: "All Shapes", comment: "Compact controls: for videos of every shape")
        }
    }

    /// The widest shape that folds them.
    var symbol: String {
        switch self {
        case .standard: "rectangle.ratio.4.to.3"
        case .widescreen: "rectangle.ratio.16.to.9"
        case .always: "pano"
        }
    }

    func folds(aspect: CGFloat) -> Bool {
        switch self {
        case .standard: aspect < 1.55
        // The shape once black bars are cut: a 16:9 clip with a dark edge
        // comes out a little wider.
        case .widescreen: aspect < 1.98
        case .always: true
        }
    }
}

/// Shown once, the next time Now Playing opens at rest on its cover.
struct MusicVideoTip: Tip {
    /// Now Playing is open, at rest.
    @Parameter(.transient) static var playerIsOpen: Bool = false
    /// Its cover is on screen, no lyrics or queue over it.
    @Parameter(.transient) static var coverIsShown: Bool = false

    var title: Text { Text("Music Videos") }
    var message: Text? { Text("Tap the cover to show the song’s music video, and again to bring the cover back.") }
    var image: Image? { Image(systemName: "play.rectangle") }
    var rules: [Rule] {
        #Rule(Self.$playerIsOpen) { $0 }
        #Rule(Self.$coverIsShown) { $0 }
    }
    var options: [Option] { Tips.MaxDisplayCount(1) }
}

enum MusicVideoFeature {
    static let enabledKey = "musicVideoEnabled"
    static let didChangeNotification = Notification.Name("MusicVideoFeatureDidChange")

    /// On unless turned off (no key needed: YouTube's own search).
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static let carriesKey = "musicVideoCarriesOn"
    /// A song ending with its video on hands over to the next one's.
    static var carriesOn: Bool { UserDefaults.standard.object(forKey: carriesKey) as? Bool ?? true }
    /// The keys are optional: without one, YouTube is searched directly.
    static var isAvailable: Bool { isEnabled }

    private static let service = "com.fares.lrc.player.youtube"
    private static let account = "youtube-api-key"
    private static let backupAccount = "youtube-api-key-2"
    /// The day (in YouTube's time zone) the main key ran out of searches.
    private static let spentDayKey = "youtubeMainKeySpentDay"

    static var apiKey: String? {
        get { read(account) }
        set { write(newValue, to: account) }
    }

    /// Used once the main key has run out of today's searches.
    static var backupAPIKey: String? {
        get { read(backupAccount) }
        set { write(newValue, to: backupAccount) }
    }

    /// The keys to try, in order: the main one first, unless it already ran
    /// out today (quotas reset at midnight Pacific time).
    static var searchKeys: [String] {
        let main = apiKey, backup = backupAPIKey
        let spent = UserDefaults.standard.string(forKey: spentDayKey) == today
        return (spent ? [backup, main] : [main, backup]).compactMap { $0 }
    }

    static func markSpent(_ key: String) {
        guard key == apiKey else { return }
        UserDefaults.standard.set(today, forKey: spentDayKey)
    }

    private static var today: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .current
        let parts = calendar.dateComponents([.year, .month, .day], from: Date())
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> String? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    private static func write(_ value: String?, to account: String) {
        SecItemDelete(query(account) as CFDictionary)
        if let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            var item = query(account)
            item[kSecValueData as String] = Data(value.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }
}

/// A YouTube video that could be the song's.
struct MusicVideoCandidate: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let channel: String
    let duration: TimeInterval
    /// Width over height of the player YouTube gives it.
    let aspect: Double
    let views: Int
    var score: Double
    /// The year it was put online (older saved choices don't have it).
    var year: Int?
    /// Its owner keeps it on YouTube (error 101/150 here): not tried again
    /// by itself.
    var isBlocked: Bool?

    var thumbnail: URL? {
        LocalMusicVideo.isLocal(id) ? LocalMusicVideo.stillURL(for: id) : URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")
    }
}

/// What was found and chosen for a song.
struct MusicVideoChoice: Codable {
    var isOn = false
    var candidates: [MusicVideoCandidate]?
    var videoID: String?
    /// Seconds into the video at the song's start; nil: guessed.
    var offset: TimeInterval?
    /// The clip's extra length comes after the song (an ending scene), not
    /// before it.
    var hasOutro: Bool?
    /// Picked by hand, or already played well: never swapped for another
    /// by itself.
    var isKept: Bool?
    /// Where the song starts in the clip, as found from YouTube's captions
    /// or chapters (for one video).
    var detection: MusicVideoDetection?
    /// A library mashup: whose clip it plays, its voice's song or its music's.
    var mashupSide: MashupClipSide?

    /// The found start, for the video chosen now.
    var detectedStart: TimeInterval? { detection?.videoID == videoID ? detection?.start : nil }
    var detectedSource: MusicVideoDetection.Source? { detection?.videoID == videoID ? detection?.source : nil }
}

/// One of a library mashup's two songs.
enum MashupClipSide: String, Codable {
    case vocals, music
}

@MainActor
enum MusicVideoStore {
    private static var fileURL: URL {
        URL.applicationSupportDirectory.appending(path: "MusicVideos/choices.json")
    }

    private static var cache: [UUID: MusicVideoChoice] = {
        var loaded = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([UUID: MusicVideoChoice].self, from: $0) } ?? [:]
        if !UserDefaults.standard.bool(forKey: unblockedKey) {
            UserDefaults.standard.set(true, forKey: unblockedKey)
            if unblock(&loaded) { write(loaded) }
        }
        if !UserDefaults.standard.bool(forKey: missesKey) {
            UserDefaults.standard.set(true, forKey: missesKey)
            if forgetMisses(&loaded) { write(loaded) }
        }
        if !UserDefaults.standard.bool(forKey: topicsKey) {
            UserDefaults.standard.set(true, forKey: topicsKey)
            if dropTopics(&loaded) { write(loaded) }
        }
        return loaded
    }()

    private static let topicsKey = "musicVideoTopicsCleared1"

    /// An album audio on its still cover ("Artist - Topic"), picked by an
    /// older search and kept once played: not a clip. The best real one
    /// found takes its place, or none.
    private static func dropTopics(_ choices: inout [UUID: MusicVideoChoice]) -> Bool {
        var changed = false
        for (id, var choice) in choices {
            guard let chosen = choice.videoID, let candidates = choice.candidates,
                  candidates.first(where: { $0.id == chosen })?.channel.hasSuffix(" - Topic") == true else { continue }
            choice.videoID = candidates
                .filter { $0.isBlocked != true && $0.score >= YouTubeSearch.acceptedScore && !$0.channel.hasSuffix(" - Topic") }
                .max { $0.score < $1.score }?.id
            choice.isKept = nil
            choice.offset = nil
            choice.hasOutro = nil
            choices[id] = choice
            changed = true
        }
        return changed
    }

    private static let unblockedKey = "musicVideoBlocksCleared1"
    private static let missesKey = "musicVideoMissesCleared1"

    /// These songs searched with nothing to play (their artist's channels
    /// changed): searched again on their next play.
    static func forgetMisses(of songs: [Song]) {
        var changed = false
        for song in songs {
            guard var choice = cache[song.id], choice.videoID == nil,
                  let candidates = choice.candidates, !YouTubeSearch.hasPick(candidates) else { continue }
            choice.candidates = nil
            cache[song.id] = choice
            changed = true
        }
        if changed { write(cache) }
    }

    /// Songs searched with nothing to play, before the search listed the
    /// videos that only play on YouTube and tried YouTube's own search
    /// too: searched again on their next play.
    private static func forgetMisses(_ choices: inout [UUID: MusicVideoChoice]) -> Bool {
        var changed = false
        for (id, var choice) in choices where choice.videoID == nil {
            guard let candidates = choice.candidates, !YouTubeSearch.hasPick(candidates) else { continue }
            choice.candidates = nil
            choices[id] = choice
            changed = true
        }
        return changed
    }

    /// YouTube's sign-in check (every video held back on a connection)
    /// once read as "its owner forbids it": those marks go, and a song
    /// moved off its best clip for it goes back to it. A video truly
    /// refused is found so again on its next play.
    private static func unblock(_ choices: inout [UUID: MusicVideoChoice]) -> Bool {
        var changed = false
        for (id, var choice) in choices {
            guard var candidates = choice.candidates,
                  let firstBlocked = candidates.firstIndex(where: { $0.isBlocked == true }) else { continue }
            for index in candidates.indices { candidates[index].isBlocked = nil }
            choice.candidates = candidates
            if choice.isKept != true, choice.offset == nil, let chosen = choice.videoID,
               let chosenIndex = candidates.firstIndex(where: { $0.id == chosen }), chosenIndex > firstBlocked,
               let best = candidates.filter({ $0.score >= YouTubeSearch.acceptedScore }).max(by: { $0.score < $1.score }),
               best.id != chosen {
                choice.videoID = best.id
                choice.hasOutro = nil
            }
            choices[id] = choice
            changed = true
        }
        return changed
    }

    static func choice(for id: UUID) -> MusicVideoChoice {
        cache[id] ?? MusicVideoChoice()
    }

    /// The saved choice, nil when nothing was ever looked up (iCloud Sync).
    static func storedChoice(for id: UUID) -> MusicVideoChoice? {
        cache[id]
    }

    /// Serial: the last choice always lands last.
    private static let writeQueue = DispatchQueue(label: "MusicVideoStore.write", qos: .utility)

    static func setChoice(_ choice: MusicVideoChoice, for id: UUID) {
        cache[id] = choice
        write(cache)
    }

    /// Encoded and written off the main thread: this runs as the video
    /// morphs in and on every nudge in the picker.
    private static func write(_ snapshot: [UUID: MusicVideoChoice]) {
        let url = fileURL
        writeQueue.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        }
    }

    static func isOn(for song: Song?) -> Bool {
        guard let song, MusicVideoFeature.isAvailable else { return false }
        return choice(for: song.id).isOn
    }

    /// Where in the video the song starts. Only the lengths can tell
    /// (the clip's sound can't be heard here): a clip much longer than the
    /// song most often opens on a scene before the music; a few seconds
    /// more are an ending card.
    static func guessedOffset(video: TimeInterval, song: TimeInterval) -> TimeInterval {
        guard video > 0, song > 0 else { return 0 }
        let extra = video - song
        // A few seconds: an ending card (or nothing).
        guard extra >= 6 else { return 0 }
        // Longer: mostly an intro before the music, a little end after.
        let ending = min(5, extra * 0.15)
        return min(240, ((extra - ending) * 2).rounded() / 2)
    }
}

enum MusicVideoError: LocalizedError {
    /// `busy`: too many searches this minute (the next key may still have some).
    case invalidKey, quota, busy, server(String), network(String)

    var errorDescription: String? {
        switch self {
        case .invalidKey: String(localized: "YouTube didn't accept the API key. Check it in Settings › Extras › YouTube Videos.")
        case .quota: String(localized: "Today's YouTube searches are used up. Try again tomorrow, or add a backup key in Settings › Extras › YouTube Videos.")
        case .busy: String(localized: "YouTube is getting too many searches. Try again in a minute.")
        case .server(let message): String(localized: "YouTube couldn't search: \(message)")
        case .network(let message): message
        }
    }
}

/// The YouTube channels an artist posts on under another name
/// ("songadaymann" for Jonathan Mann): their videos count as the artist's
/// in the search. Synced with the settings.
enum MusicVideoChannels {
    static let key = "musicVideoArtistChannels"

    static func artist(of song: Song) -> String { LibraryIndex.artistName(for: song) }

    static func names(for artist: String) -> [String] {
        stored()[compact(artist)] ?? []
    }

    static func setNames(_ names: [String], for artist: String) {
        var all = stored()
        all[compact(artist)] = names.isEmpty ? nil : names
        // Kept even when empty: a removal reaches the other devices.
        UserDefaults.standard.set(all, forKey: key)
    }

    /// Lowercased, without accents, spaces or signs: "Song A Day Mann"
    /// is the channel "songadaymann".
    static func compact(_ text: String) -> String {
        String(YouTubeSearch.normalized(text).lowercased().filter { $0.isLetter || $0.isNumber })
    }

    /// The video's channel (or its title) is one of the artist's others.
    static func matches(channel: String, title: String, for song: Song) -> Bool {
        let names = names(for: artist(of: song)).map(compact).filter { $0.count >= 3 }
        guard !names.isEmpty else { return false }
        let channel = compact(channel), title = compact(title)
        return names.contains { channel.contains($0) || title.contains($0) }
    }

    private static func stored() -> [String: [String]] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: [String]] ?? [:]
    }
}

/// The YouTube Data API: a search (100 of the 10,000 daily units), then
/// the videos' lengths and shapes (1 unit).
enum YouTubeSearch {
    static func query(for song: Song) -> String {
        searchable("\(song.artist) \(cleanTitle(song.title))")
    }

    /// YouTube's search finds nothing with symbols in the words ("♫ Song",
    /// emoji), even when the video's title has them: words only.
    static func searchable(_ text: String) -> String {
        text.replacingOccurrences(of: #"[\p{So}\p{Sk}\p{Cs}\x{FE0F}\x{200D}]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func candidates(for song: Song, query: String? = nil, key: String) async throws -> [MusicVideoCandidate] {
        var search = URLComponents(string: "https://www.googleapis.com/youtube/v3/search")!
        search.queryItems = [
            .init(name: "part", value: "snippet"),
            .init(name: "type", value: "video"),
            .init(name: "maxResults", value: "15"),
            .init(name: "videoEmbeddable", value: "true"),
            .init(name: "fields", value: "items(id/videoId,snippet(title,channelTitle,publishedAt))"),
            .init(name: "q", value: query.map(searchable) ?? Self.query(for: song)),
            .init(name: "key", value: key)
        ]
        struct SearchResponse: Decodable {
            struct Item: Decodable {
                struct ID: Decodable { let videoId: String? }
                struct Snippet: Decodable { let title: String; let channelTitle: String; let publishedAt: String? }
                let id: ID
                let snippet: Snippet
            }
            let items: [Item]
        }
        let found = try JSONDecoder().decode(SearchResponse.self, from: try await get(search.url!))
        let snippets = Dictionary(found.items.compactMap { item in item.id.videoId.map { ($0, item.snippet) } }, uniquingKeysWith: { a, _ in a })
        guard !snippets.isEmpty else { return [] }

        var details = URLComponents(string: "https://www.googleapis.com/youtube/v3/videos")!
        details.queryItems = [
            .init(name: "part", value: "contentDetails,statistics,player,status"),
            .init(name: "maxWidth", value: "1280"),
            .init(name: "fields", value: "items(id,contentDetails/duration,statistics/viewCount,player(embedWidth,embedHeight),status/embeddable)"),
            .init(name: "id", value: found.items.compactMap(\.id.videoId).joined(separator: ",")),
            .init(name: "key", value: key)
        ]
        struct VideosResponse: Decodable {
            struct Item: Decodable {
                struct Content: Decodable { let duration: String }
                struct Stats: Decodable { let viewCount: String? }
                struct Player: Decodable { let embedWidth: Flexible?; let embedHeight: Flexible? }
                struct Status: Decodable { let embeddable: Bool? }
                let id: String
                let contentDetails: Content
                let statistics: Stats?
                let player: Player?
                let status: Status?
            }
            let items: [Item]
        }
        let videos = try JSONDecoder().decode(VideosResponse.self, from: try await get(details.url!)).items
        let order = found.items.compactMap(\.id.videoId)
        let candidates: [MusicVideoCandidate] = videos.compactMap { item in
            guard let snippet = snippets[item.id] else { return nil }
            let width = item.player?.embedWidth?.value ?? 16
            let height = item.player?.embedHeight?.value ?? 9
            var candidate = MusicVideoCandidate(
                id: item.id,
                title: unescape(snippet.title),
                channel: unescape(snippet.channelTitle),
                duration: isoDuration(item.contentDetails.duration),
                aspect: height > 0 ? min(max(width / height, 0.5), 2.5) : 16 / 9,
                views: Int(item.statistics?.viewCount ?? "") ?? 0,
                score: 0,
                year: snippet.publishedAt.flatMap { Int($0.prefix(4)) }
            )
            // Listed, so the right one isn't missing; never played by itself.
            if item.status?.embeddable == false { candidate.isBlocked = true }
            candidate.score = score(candidate, for: song)
            return candidate
        }
        // Best first; YouTube's own order breaks ties.
        return candidates.sorted {
            $0.score != $1.score ? $0.score > $1.score : (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0)
        }
    }

    /// Good enough to play without asking.
    static let acceptedScore = 3.0

    /// One of them plays by itself.
    static func hasPick(_ found: [MusicVideoCandidate]) -> Bool {
        found.contains { $0.isBlocked != true && $0.score >= acceptedScore }
    }

    /// Why none plays: the song's video only plays on YouTube, YouTube only
    /// has its audio, or nothing was found.
    static func missingMessage(_ found: [MusicVideoCandidate], for song: Song) -> String {
        if found.contains(where: { $0.isBlocked == true && $0.score >= acceptedScore }) {
            return String(localized: "Its owner only lets this video play on YouTube. Touch and hold the cover, then Wrong Video/Timing?, to pick another.")
        }
        let songWords = words(normalized(cleanTitle(song.title)))
        let audioOnly = !songWords.isEmpty && found.contains { candidate in
            let titleWords = Set(words(normalized(candidate.title)))
            return candidate.channel.hasSuffix(" - Topic") && songWords.allSatisfy(titleWords.contains)
        }
        if audioOnly {
            return String(localized: "YouTube only has this song's audio, no music video. Touch and hold the cover, then Wrong Video/Timing?, to pick one.")
        }
        return String(localized: "No music video found. Touch and hold the cover, then Wrong Video/Timing?, to pick one.")
    }

    /// Both searches' videos, once each, best first.
    static func merged(_ first: [MusicVideoCandidate], _ second: [MusicVideoCandidate]) -> [MusicVideoCandidate] {
        let ids = Set(first.map(\.id))
        return (first + second.filter { !ids.contains($0.id) }).enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element)
    }

    /// A real clip, not a still cover with the audio, a lyric video, a
    /// live take or someone else's version.
    static func score(_ video: MusicVideoCandidate, for song: Song) -> Double {
        let title = normalized(video.title)
        let channel = normalized(video.channel)
        let songTitle = normalized(cleanTitle(song.title))
        var score = 0.0

        // "Artist - Topic" channels only carry the album audio on its cover.
        if video.channel.hasSuffix(" - Topic") { return -100 }
        let match = titleMatch(video.title, for: song)
        let found = match.found
        score += found >= 0.99 && match.together ? 3 : (found >= 0.6 ? 0 : -4)
        // Neither on the artist's channels nor naming them: most likely
        // someone else's video that happens to share a word or two.
        let byArtist = isByArtist(video, for: song)
        score += byArtist ? 2 : -1.5
        let notClip = ["lyric", "lyrics", "paroles", "letra", "audio", "visualizer", "visualiser", "karaoke", "cover", "reaction", "live", "concert", "slowed", "sped up", "speed up", "8d", "remix", "instrumental", "nightcore", "1 hour", "loop", "acoustic", "piano", "tutorial", "behind the scenes", "making of", "teaser", "trailer", "shorts"]
        for word in notClip where title.contains(word) && !songTitle.contains(word) {
            score -= 5
        }

        if song.duration > 0, video.duration > 0 {
            let extra = video.duration - song.duration
            if extra < -max(20, song.duration * 0.15) || extra > 300 { score -= 8 }
            score -= abs(extra) / 40
        }
        // Length and year tell takes of the right song apart; they don't
        // make another video right. Nor does being an official clip or
        // a popular one: another song's is no closer.
        guard found >= 0.6 else {
            if byArtist, video.views > 0 { score += log10(Double(video.views)) * 0.3 }
            return score
        }
        if channel.contains("vevo") { score += 2 }
        let clip = ["official video", "official music video", "clip officiel", "music video", "videoclip", "video oficial", "official mv", " mv", "(official)", "[official]", "clip"]
        if clip.contains(where: title.contains) { score += 4 }
        if song.duration > 0, video.duration > 0, abs(video.duration - song.duration) <= 4 {
            // The same length to a few seconds: most likely this very take.
            score += 1.5
        }
        // The song's year: a video from before is an earlier version (a
        // first take, a demo), one from that year (or the next) its own.
        if song.year > 1900, let year = video.year {
            if year == song.year || year == song.year + 1 {
                score += 2.5
            } else if year < song.year {
                score -= 2.5
            }
        }
        if video.views > 0 { score += log10(Double(video.views)) * 0.3 }
        return score
    }

    /// On the artist's channels (or the other names given to them), or
    /// naming them in its title.
    static func isByArtist(_ video: MusicVideoCandidate, for song: Song) -> Bool {
        let artist = normalized(song.artist.components(separatedBy: CharacterSet(charactersIn: ",&")).first ?? song.artist)
        if !artist.isEmpty, normalized(video.channel).contains(artist) || normalized(video.title).contains(artist) { return true }
        return MusicVideoChannels.matches(channel: video.channel, title: video.title, for: song)
    }

    /// Worth listing for the song's own search: it has its title, or is
    /// the artist's. YouTube fills a thin search with famous clips.
    static func isRelevant(_ video: MusicVideoCandidate, for song: Song) -> Bool {
        // A short title as such, its words in a row: "Original Pitch Pilot"
        // isn't "The Pitch".
        let match = titleMatch(video.title, for: song)
        return (match.found >= 0.6 && match.together) || isByArtist(video, for: song)
    }

    /// Little words don't make a title: "The Pitch" is about "pitch".
    private static let minorWords: Set<String> = [
        "the", "a", "an", "of", "to", "in", "on", "and", "or", "for", "is", "my", "your", "me", "you", "it", "at", "by", "with",
        "le", "la", "les", "l", "un", "une", "des", "de", "du", "d", "et", "en", "au", "aux",
        "el", "los", "las", "y", "der", "die", "das", "und",
    ]

    /// How much of the song's title the video's has (punctuation aside:
    /// "Hey, Defriender!" is "Song A Day #782: Hey, Defriender"), and
    /// whether as the song's title, its words in a row: "Original Pitch"
    /// isn't "The Pitch". Long titles may be worded a bit differently.
    static func titleMatch(_ videoTitle: String, for song: Song) -> (found: Double, together: Bool) {
        let all = words(normalized(cleanTitle(song.title)))
        let meaningful = all.filter { !minorWords.contains($0) }
        let songWords = meaningful.isEmpty ? all : meaningful
        let titleList = words(normalized(videoTitle))
        guard !songWords.isEmpty else { return (1, true) }
        let titleWords = Set(titleList)
        let count = songWords.filter { word in titleWords.contains(word) || titleWords.contains { sameWord(word, $0) } }.count
        let together = all.count >= 4 || (titleList.count >= all.count && (0...(titleList.count - all.count)).contains { start in
            zip(titleList[start..<(start + all.count)], all).allSatisfy { sameWord($0, $1) }
        })
        return (Double(count) / Double(songWords.count), together)
    }

    /// The same word, or one letter off in a long one ("Deleware",
    /// "Eveything", "Parole"): a typo on one side or the other.
    static func sameWord(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        var x = Array(a), y = Array(b)
        guard min(x.count, y.count) >= 5, abs(x.count - y.count) <= 1 else { return false }
        if x.count == y.count {
            let differ = x.indices.filter { x[$0] != y[$0] }
            if differ.count == 1 { return true }
            // Two letters swapped.
            return differ.count == 2 && differ[1] == differ[0] + 1 && x[differ[0]] == y[differ[1]] && x[differ[1]] == y[differ[0]]
        }
        if x.count > y.count { swap(&x, &y) }
        var index = 0
        while index < x.count, x[index] == y[index] { index += 1 }
        return Array(x[index...]) == Array(y[(index + 1)...])
    }

    /// Its own connection, kept warm between the two requests (and the
    /// next search); a stuck network gives up quickly.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 8
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    private static func get(_ url: URL) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch {
            throw MusicVideoError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct Failure: Decodable {
                struct Body: Decodable {
                    struct Reason: Decodable { let reason: String? }
                    let message: String?
                    let errors: [Reason]?
                }
                let error: Body
            }
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            let reasons = failure?.error.errors?.compactMap(\.reason) ?? []
            let message = failure?.error.message ?? ""
            // A spent key also comes back as 429 "rateLimitExceeded", the
            // day's limit only named in the message.
            let limited = status == 429 || reasons.contains { reason in
                ["quota", "ratelimit", "dailylimit"].contains { reason.lowercased().contains($0) }
            } || message.lowercased().contains("quota exceeded")
            if limited {
                let perMinute = message.lowercased().contains("per minute") || message.lowercased().contains("per 100 seconds")
                throw perMinute ? MusicVideoError.busy : MusicVideoError.quota
            }
            if status == 400 || status == 403, reasons.contains(where: { $0.contains("key") || $0 == "forbidden" || $0 == "accessNotConfigured" }) || status == 400 {
                throw MusicVideoError.invalidKey
            }
            throw MusicVideoError.server(failure?.error.message ?? "\(status)")
        }
        return data
    }

    // MARK: Without a key

    /// YouTube's own search, as its website does it (no key, no daily
    /// limit), then each video's shape from its embed info, which also
    /// leaves out the ones that can't play here.
    static func keylessCandidates(for song: Song, query: String? = nil) async throws -> [MusicVideoCandidate] {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/search?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "context": ["client": ["clientName": "WEB", "clientVersion": "2.20251120.00.00", "hl": "en", "gl": "US"]],
            "query": query.map(searchable) ?? Self.query(for: song),
            // Videos only.
            "params": "EgIQAQ=="
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        var renderers: [[String: Any]] = []
        // YouTube sometimes answers "no results" for a search that has
        // some (about one in two for a few titles): asked again once.
        for _ in 0..<2 where renderers.isEmpty {
            let data = try await load(request)
            guard let json = try? JSONSerialization.jsonObject(with: data) else { throw MusicVideoError.server("search") }
            collectVideoRenderers(in: json, into: &renderers)
        }
        var seen = Set<String>()
        let thisYear = Calendar.current.component(.year, from: Date())
        let listed: [MusicVideoCandidate] = renderers.compactMap { item in
            guard let id = item["videoId"] as? String, seen.insert(id).inserted,
                  let title = text(item["title"]) else { return nil }
            // The album audio on its cover: listed under the artist here,
            // its description gives it away (the API names it "… - Topic").
            let about = (item["detailedMetadataSnippets"] as? [[String: Any]])?.compactMap { text($0["snippetText"]) }.joined(separator: " ") ?? ""
            let owner = text(item["ownerText"]) ?? text(item["longBylineText"]) ?? ""
            return MusicVideoCandidate(
                id: id,
                title: title,
                channel: about.contains("Provided to YouTube by") && !owner.hasSuffix(" - Topic") ? owner + " - Topic" : owner,
                duration: clockDuration(text(item["lengthText"]) ?? ""),
                aspect: 16 / 9,
                views: Int((text(item["viewCountText"]) ?? "").filter(\.isNumber)) ?? 0,
                score: 0,
                year: text(item["publishedTimeText"]).flatMap { yearsAgo($0) }.map { thisYear - $0 }
            )
        }
        // Live streams (no length) aside; the API's count.
        let videos = Array(listed.filter { $0.duration > 0 }.prefix(15))
        guard !videos.isEmpty else { return [] }

        let shaped = await withTaskGroup(of: (Int, MusicVideoCandidate?).self) { group in
            for (index, video) in videos.enumerated() {
                group.addTask { (index, await withShape(video)) }
            }
            var results = [MusicVideoCandidate?](repeating: nil, count: videos.count)
            for await (index, video) in group { results[index] = video }
            return results
        }
        let order = videos.map(\.id)
        let candidates: [MusicVideoCandidate] = shaped.compactMap { video in
            guard var video else { return nil }
            video.score = score(video, for: song)
            return video
        }
        return candidates.sorted {
            $0.score != $1.score ? $0.score > $1.score : (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0)
        }
    }

    /// The video's shape from its embed info, marked when it can't be
    /// embedded (401/403). A failed lookup keeps it, 16:9.
    private static func withShape(_ video: MusicVideoCandidate) async -> MusicVideoCandidate? {
        var components = URLComponents(string: "https://www.youtube.com/oembed")!
        components.queryItems = [
            .init(name: "url", value: "https://www.youtube.com/watch?v=\(video.id)"),
            .init(name: "format", value: "json")
        ]
        guard let url = components.url, let (data, response) = try? await session.data(from: url) else { return video }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            // Its owner keeps it on YouTube: listed, so it isn't missing,
            // and never played by itself.
            var blocked = video
            blocked.isBlocked = true
            return blocked
        }
        struct Embed: Decodable { let width: Double?; let height: Double? }
        guard (200..<300).contains(status), let embed = try? JSONDecoder().decode(Embed.self, from: data),
              let width = embed.width, let height = embed.height, height > 0 else { return video }
        return MusicVideoCandidate(id: video.id, title: video.title, channel: video.channel, duration: video.duration,
                                   aspect: min(max(width / height, 0.5), 2.5), views: video.views, score: 0, year: video.year)
    }

    private static func collectVideoRenderers(in value: Any, into result: inout [[String: Any]]) {
        if let object = value as? [String: Any] {
            for (key, child) in object {
                if key == "videoRenderer", let renderer = child as? [String: Any] {
                    result.append(renderer)
                } else {
                    collectVideoRenderers(in: child, into: &result)
                }
            }
        } else if let array = value as? [Any] {
            for child in array { collectVideoRenderers(in: child, into: &result) }
        }
    }

    /// YouTube's text: `simpleText`, or its `runs` joined.
    private static func text(_ value: Any?) -> String? {
        guard let object = value as? [String: Any] else { return nil }
        if let simple = object["simpleText"] as? String { return simple }
        let runs = (object["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        return runs.isEmpty ? nil : runs.joined()
    }

    /// "1:02:03" → seconds.
    static func clockDuration(_ text: String) -> TimeInterval {
        text.split(separator: ":").reduce(0) { $0 * 60 + (Double($1.trimmingCharacters(in: .whitespaces)) ?? 0) }
    }

    /// "17 years ago" → 17; "3 months ago" → 0.
    static func yearsAgo(_ text: String) -> Int? {
        let lowered = text.lowercased()
        guard lowered.contains("ago") else { return nil }
        guard lowered.contains("year") else { return 0 }
        return Int(lowered.split(separator: " ").first { Int($0) != nil } ?? "")
    }

    private static func load(_ request: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw MusicVideoError.network(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 429 { throw MusicVideoError.busy }
        guard (200..<300).contains(status) else { throw MusicVideoError.server("\(status)") }
        return data
    }

    /// "Song (feat. X) [Remastered]" → "Song".
    static func cleanTitle(_ title: String) -> String {
        var text = title
        for pattern in [#"\s*[\(\[][^\)\]]*[\)\]]"#, #"\s+-\s+.*$"#, #"\s+(feat|ft)\.?\s.*$"#] {
            text = text.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return text.trimmingCharacters(in: .whitespaces).isEmpty ? title : text.trimmingCharacters(in: .whitespaces)
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func unescape(_ text: String) -> String {
        var result = text
        for (entity, character) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">")] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }

    /// "PT1H3M5S" → seconds.
    static func isoDuration(_ text: String) -> TimeInterval {
        var total = 0.0, number = ""
        for character in text {
            if character.isNumber || character == "." {
                number.append(character)
            } else {
                let value = Double(number) ?? 0
                switch character {
                case "H": total += value * 3600
                case "M": total += value * 60
                case "S": total += value
                default: break
                }
                number = ""
            }
        }
        return total
    }

    /// Google's APIs send some numbers as strings.
    struct Flexible: Decodable {
        let value: Double
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Double.self) {
                value = number
            } else {
                value = Double(try container.decode(String.self)) ?? 0
            }
        }
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Plays the chosen video, muted and hidden, kept in time with the song
/// from the player's own clock. It's shown in the cover's place only once
/// it truly plays (no loading, no ad, no YouTube chrome), and gives its
/// colors to the background.
@MainActor
final class MusicVideoPlayer: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = MusicVideoPlayer()
    static let colorsDidChange = Notification.Name("MusicVideoColorsDidChange")

    /// The song whose video stands in for its cover right now.
    @Published private(set) var shownSongID: UUID? {
        didSet { isShowing = shownSongID != nil }
    }
    /// Read on every display-link frame, without `Published`'s lookup.
    private var isShowing = false
    /// Width over height of what's shown (black bars left out).
    @Published private(set) var aspect: CGFloat = 16 / 9
    @Published private(set) var isSearching = false {
        didSet { checkBridge() }
    }
    @Published private(set) var message: String? {
        didSet { if message == nil { messageLink = nil } }
    }
    /// The clip on YouTube, offered with a message about a video only
    /// YouTube may play.
    @Published private(set) var messageLink: URL?

    /// Swiped away.
    func dismissMessage() {
        messageTask?.cancel()
        withAnimation(.smooth) { message = nil }
    }

    /// The music paused, the clip opened where the song is.
    func openMessageLink() {
        guard let url = messageLink else { return }
        if MusicPlayerService.shared.isPlaying { MusicPlayerService.shared.pause() }
        UIApplication.shared.open(url)
        dismissMessage()
    }
    /// Bumped when a song's choice changes (menus follow).
    @Published private(set) var revision = 0
    private(set) var colors: [UIColor]? {
        didSet { NotificationCenter.default.post(name: Self.colorsDidChange, object: nil) }
    }

    private var song: Song?
    private var videoID: String?
    private var offset: TimeInterval = 0

    /// A merged song: each part's own clip, in one page, the second taking
    /// over with the song's transition (a cut, or a fade of the pictures).
    private struct MergeTiming: Equatable {
        var ids: [String]
        /// Where each part starts in its own song.
        var starts: [TimeInterval]
        var offsets: [TimeInterval]
        var durations: [TimeInterval]
        var aspects: [CGFloat]
        var secondAt: TimeInterval
        var overlap: TimeInterval
        var isCut: Bool

        /// How much of the second clip shows, 0 to 1.
        func mix(at time: TimeInterval) -> Double {
            if isCut || overlap < 0.05 { return time >= secondAt ? 1 : 0 }
            let x = min(1, max(0, (time - secondAt) / overlap))
            return x * x * (3 - 2 * x)
        }

        /// Where each clip should be, at this time of the merged song.
        func targets(at time: TimeInterval) -> (TimeInterval, TimeInterval) {
            (time + starts[0] + offsets[0], time - secondAt + starts[1] + offsets[1])
        }

        /// Video time minus song time, for the clip in front.
        func offset(of part: Int) -> TimeInterval {
            starts[part] + offsets[part] - (part == 1 ? secondAt : 0)
        }
    }

    private var mergeTiming: MergeTiming?
    /// The clip in front (0 or 1) while a merged song plays.
    private var leadPart = 0

    /// A library mashup plays one of its songs' clips, in that song's time:
    /// from where the mashup was cut, and as fast as its voice was sung.
    /// A remix plays its song's, wherever its voice is in it.
    private struct ClipTiming: Equatable {
        /// Added to the mashup's time (before `rate`).
        var shift: TimeInterval
        /// Clip seconds per second of the mashup.
        var rate: Double
        /// The music rearranged: where its clip jumps along with it.
        var seams: [MashupSeam] = []
        /// A remix's: where its song is, section by section.
        var cues: [RemixCue] = []

        static let plain = ClipTiming(shift: 0, rate: 1)

        func songTime(_ time: TimeInterval) -> TimeInterval {
            if let cue = cue(at: time) { return cue.time + (time - cue.at) * cue.rate }
            return seams.musicTime(time + shift) * rate
        }

        func rate(at time: TimeInterval) -> Double { cue(at: time)?.rate ?? rate }

        private func cue(at time: TimeInterval) -> RemixCue? { cues.last { $0.at <= time } ?? cues.first }
    }

    private var clipTiming = ClipTiming.plain
    /// The song whose clip is loaded (the song itself, or a mashup's).
    private var clipSongID: UUID?

    /// Where the clip should be at this time of the song playing.
    private func videoTime(at time: TimeInterval) -> TimeInterval {
        clipTiming.songTime(time) + offset
    }

    /// The song whose clip plays for this one: itself, for a remix the song
    /// it's made from, or for a library mashup the one of its two songs
    /// picked for it (nil until then).
    func clipSong(for song: Song) -> Song? {
        if let origin = song.remix {
            guard let source = AppModel.shared.libraryService.song(withID: origin.song),
                  Self.merge(of: source) == nil, !RemixLibrary.cues(of: song).isEmpty else { return nil }
            return source
        }
        guard let origin = song.mashup else { return song }
        guard let side = MusicVideoStore.choice(for: song.id).mashupSide,
              let source = MashupLibrary.song(of: origin, side: side),
              Self.merge(of: source) == nil else { return nil }
        return source
    }

    private func clipTiming(for song: Song) -> ClipTiming {
        if song.remix != nil { return ClipTiming(shift: 0, rate: 1, cues: RemixLibrary.cues(of: song)) }
        guard let origin = song.mashup, let side = MusicVideoStore.choice(for: song.id).mashupSide else { return .plain }
        let start = origin.settings.trimStart ?? 0
        switch side {
        case .music: return ClipTiming(shift: start, rate: 1, seams: origin.settings.seams ?? [])
        case .vocals: return ClipTiming(shift: start - origin.settings.offset, rate: MashupLibrary.vocalsSpeed(of: song))
        }
    }

    /// A library mashup's cover touched: which of its songs' clips is asked first.
    @Published var asksMashupClip: Song?

    /// The side not shown now, to switch to from the menu.
    func otherMashupSide(of song: Song) -> MashupClipSide? {
        guard let origin = song.mashup, let side = MusicVideoStore.choice(for: song.id).mashupSide else { return nil }
        let other: MashupClipSide = side == .vocals ? .music : .vocals
        return MashupLibrary.song(of: origin, side: other) == nil ? nil : other
    }

    /// The clip of one of the mashup's songs, in step with the mashup.
    func showMashupClip(_ side: MashupClipSide, for song: Song) {
        guard MusicVideoFeature.isAvailable, song.mashup != nil, song.id == self.song?.id else { return }
        var choice = MusicVideoStore.choice(for: song.id)
        choice.mashupSide = side
        choice.isOn = true
        MusicVideoStore.setChoice(choice, for: song.id)
        wantedSongID = song.id
        hiddenSongID = nil
        reload()
        revision += 1
        MotionArtworkState.shared.refresh(for: song)
    }

    private static func merge(of song: Song) -> SongMerge? {
        guard let merge = SongMergeService.shared.merge(for: song.id), merge.parts.count == 2 else { return nil }
        return merge
    }

    /// The songs whose clips play for this one: its two parts when merged.
    func videoSongs(for song: Song) -> [Song] {
        if song.isMade { return clipSong(for: song).map { [$0] } ?? [] }
        return Self.merge(of: song)?.parts.map(\.song) ?? [song]
    }

    /// A part of the merged song playing now.
    private func isPartOfCurrent(_ song: Song) -> Bool {
        guard let current = self.song, current.id != song.id else { return false }
        return videoSongs(for: current).contains { $0.id == song.id }
    }

    /// The clip on YouTube, where it is now (or the song's chosen one).
    func youTubeURL(for song: Song) -> URL? {
        let first = videoSongs(for: song).first ?? song
        let id = song.id == self.song?.id ? (videoID ?? MusicVideoStore.choice(for: first.id).videoID) : MusicVideoStore.choice(for: first.id).videoID
        guard let id, !LocalMusicVideo.isLocal(id) else { return nil }
        let time = song.id == self.song?.id ? max(0, Int(videoTime(at: MusicPlayerService.shared.preciseCurrentTime).rounded())) : 0
        return URL(string: "https://www.youtube.com/watch?v=\(id)" + (time > 0 ? "&t=\(time)s" : ""))
    }
    private var videoDuration: TimeInterval = 0
    /// Width over height of YouTube's player for this video.
    private var embedAspect: CGFloat = 16 / 9
    private var isReady = false
    private var hasPlayed = false
    /// When it first played, and whether it is in step with the song: it
    /// shows once in step, so it doesn't jump to catch up in sight.
    private var firstPlayedAt: Date?
    private var isInSync = false
    private var isAd = false
    private var lastSeek = Date.distantPast
    private var tickTimer: Timer?
    private var colorTimer: Timer?
    private var searchTask: Task<Void, Never>?
    private var messageTask: Task<Void, Never>?
    private var hosts: [ObjectIdentifier: Weak] = [:]
    /// The picture within the video's own frames (black bars burned into
    /// the clip left out), as fractions, and the frames' shape.
    private var content = BarSample.full
    private var nativeAspect: CGFloat?
    private var barSamples: [BarSample] = []
    private var isSamplingBars = false
    /// Chosen in the sheet: a failure isn't covered up by the next result.
    private var pickedByHand = false
    /// Lyrics open: the video lives in the small cover beside the title.
    var isSuppressed = false {
        didSet { if oldValue != isSuppressed { rehost() } }
    }
    /// Something opened over the player (the song chat): the video, drawn
    /// above the app's views, hides under it.
    var isCovered = false {
        didSet {
            guard oldValue != isCovered else { return }
            carrier.isHidden = isCovered
        }
    }
    /// The full screen player is open (not collapsed into the mini player).
    var isPlayerPresented = false {
        didSet {
            guard oldValue != isPlayerPresented else { return }
            rehost()
            if isPlayerPresented, let song, wantedSongID != song.id, MusicVideoAutoMode.current == .always, autoWants(song) {
                wantedSongID = song.id
                reload()
                MotionArtworkState.shared.refresh(for: song)
            }
        }
    }
    /// The clip's own still, under the video until its first frame plays
    /// (its black bars cut off, like the video's).
    private(set) var thumbnail: UIImage?
    /// The video's latest frame: what a flying copy shows.
    private(set) var lastFrame: UIImage?
    private var thumbnailImage: UIImage? {
        didSet { thumbnail = thumbnailImage.map(picture(of:)) }
    }
    private var lastFrameImage: UIImage? {
        didSet { lastFrame = lastFrameImage.map(picture(of:)) }
    }
    /// What stands for the video when it can't be there itself.
    var still: UIImage? { lastFrame ?? thumbnail }
    static let stateDidChange = Notification.Name("MusicVideoStateDidChange")
    /// The video is truly playing (not loading): only then are its frames
    /// read for colors.
    private var isPlayingNow = false

    private struct Weak { weak var view: MusicVideoHostView? }

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(boost), name: UIDevice.orientationDidChangeNotification, object: nil)
        // Play and pause resize the cover, wherever they come from.
        playingObserver = MusicPlayerService.shared.$isPlaying.removeDuplicates().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.boost() }
        }
    }

    // MARK: Pace

    /// Something may move: the follow loop back to full rate, and a fresh
    /// frame from the page for a move's still.
    @objc func boost() {
        lastMotionAt = CACurrentMediaTime()
        guard followsSlowly else { return }
        followsSlowly = false
        displayLink?.preferredFrameRateRange = Self.followRate
        updateFramePace(captureNow: true)
    }

    /// Moving, the video keeps pace with its place at the screen's rate:
    /// at 60 Hz it stepped every other frame beside a player moving at 120.
    private static var followRate: CAFrameRateRange { ThermalFrameRate.range }

    private func slowDownIfIdle(at now: CFTimeInterval) {
        guard !followsSlowly, now - lastMotionAt > 0.6, let displayLink else { return }
        followsSlowly = true
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 15)
        updateFramePace(captureNow: false)
    }

    /// Black bars are still being looked for: frames keep coming fast.
    private var barsSettled: Bool {
        guard let videoID else { return true }
        return MusicVideoBars.saved(for: videoID) != nil || barSamples.count >= 40
    }

    private func updateFramePace(captureNow: Bool) {
        let fast = !followsSlowly || !barsSettled
        if LocalMusicVideo.isLocal(videoID) {
            framesFast = fast
            if captureNow, fast {
                lastCanvasFrameAt = .distantPast
                sampleFrame()
            }
            return
        }
        guard fast != framesFast || captureNow, let videoFrame, videoID != nil else { return }
        framesFast = fast
        webView.evaluateJavaScript("window.vp_frames && vp_frames(\(fast), \(captureNow && fast)); 0", in: videoFrame, in: .page) { _ in }
    }

    /// Touches anywhere in the windows the video is seen in.
    private func watchTouches(in window: UIWindow?) {
        guard let window, !watchedWindows.contains(window) else { return }
        watchedWindows.add(window)
        window.addGestureRecognizer(TouchWatcher { MusicVideoPlayer.shared.boost() })
    }

    /// The one view holding the video. It never moves between places (a
    /// moved video shows black until it draws again): it lies over the
    /// window's content and follows the place's frame on screen, frame by
    /// frame, flights included (WebKit's video ignores animations, not
    /// plain moves).
    private(set) lazy var carrier: MusicVideoCarrier = {
        let carrier = MusicVideoCarrier(webView: nil)
        carrier.alpha = 0
        return carrier
    }()
    /// The place the video follows.
    private weak var target: MusicVideoHostView?
    private var displayLink: CADisplayLink?
    /// Nothing has moved for a while: the follow loop runs slowly (a
    /// display link at the screen's full rate keeps ProMotion at 120 Hz and
    /// wakes the app 120 times a second). Any touch, or anything about to
    /// move a place, brings it back to full rate before the first frame.
    private var followsSlowly = false
    private var lastMotionAt: CFTimeInterval = 0
    /// The page draws a frame of the video every 0.35 s (for the still a
    /// move shows, the colors, the black bars); every 1.5 s while idle.
    private var framesFast = true
    private var watchedWindows = NSHashTable<UIWindow>.weakObjects()
    private var playingObserver: AnyCancellable?

    /// Made on first use, once a video is asked for: unloading touched it
    /// at launch, and the player's first opening with it (its places move
    /// the carrier), starting a web page and its processes for nothing.
    private(set) lazy var webView: WKWebView = {
        let view = makeWebView()
        carrier.replace(webView: view)
        return view
    }()
    private var hasWebView = false

    /// A fresh page, in a fresh web process: a stuck one (a video that no
    /// longer loads, whatever is asked) only gets better this way.
    private func renewWebView() {
        let old = webView
        old.configuration.userContentController.removeScriptMessageHandler(forName: "video")
        old.navigationDelegate = nil
        old.stopLoading()
        old.removeFromSuperview()
        videoFrame = nil
        webView = makeWebView()
        carrier.replace(webView: webView)
        vpLog("web view renewed")
    }

    private func makeWebView() -> WKWebView {
        hasWebView = true
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsAirPlayForMediaPlayback = false
        // Only when asked, from the full screen's button.
        configuration.allowsPictureInPictureMediaPlayback = true
        let controller = WKUserContentController()
        controller.add(self, name: "video")
        // In YouTube's frame: none of its own buttons, titles or overlays,
        // and word of ads (the cover stays while one plays).
        controller.addUserScript(WKUserScript(source: Self.frameScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        configuration.userContentController = controller
        // Born at its one size: a narrower page shows zoomed in (its
        // viewport is the device's width and can't zoom out).
        let width = Self.stageWidth
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: width / max(0.5, embedAspect)), configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        // The page fills the video's box even over the screen's edges (in
        // full screen, the home indicator's inset showed as a black band).
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.isUserInteractionEnabled = false
        view.alpha = 0
        view.navigationDelegate = self
        return view
    }

    // MARK: Choosing

    func setSong(_ song: Song?) {
        guard song?.id != self.song?.id else { return }
        // Full screen stays on into the next song: its cover and title
        // over the last frame, until its own video plays.
        let carries = song.map(carriesFullScreen(into:)) ?? false
        let outgoing = carries ? still : nil
        // In the player, its card is already over the last video (see
        // `carry(into:)`).
        let keepsFrame = song != nil && carriedSongID == song?.id
        // Away from the app nothing loads: caught up with on the way back.
        if !appIsActive, MusicVideoFeature.carriesOn, wantedSongID != nil, wantedSongID == self.song?.id { carriesOnReturn = true }
        self.song = song
        hiddenSongID = nil
        wantedSongID = song.flatMap { carries || keepsFrame || autoWants($0) ? $0.id : nil }
        bridgedSongID = carries ? song?.id : nil
        if carries, let song {
            fullScreen?.bridge(to: song, from: outgoing)
        } else if fullScreen != nil, shownSongID == nil {
            // Still waiting for the last one's video.
            closeFullScreen()
        }
        reload()
        checkBridge()
    }

    // MARK: From one video to the next

    /// The song whose card holds the last video's place, in its very frame,
    /// until its own plays.
    private(set) var carriedSongID: UUID?
    private var isCarrying: Bool { carriedSongID != nil }
    /// What lies under the card meanwhile, at the video's place (seen
    /// before it lands there).
    private(set) var carryStill: UIImage?
    /// The song it comes from: for a pass or two, what's on screen is still
    /// drawn for that one, and its place mustn't fold away.
    private var carriedFromID: UUID?
    /// The neighbour's card, drawn as a swipe starts: on its landing there
    /// is no time for it (the frame went black meanwhile).
    private var preparedStill: (id: UUID, aspect: CGFloat, image: UIImage)?

    /// Whether the video's place is this song's (its own, or the last
    /// one's while the next is being drawn).
    func holdsPlace(of id: UUID?) -> Bool {
        guard let id, shownSongID != nil else { return false }
        return shownSongID == id || (isCarrying && carriedFromID == id)
    }

    /// The shape a song's video will have, when it was measured before:
    /// swiped to, it comes in with it, and nothing moves once landed.
    func carriedShape(for song: Song) -> CGFloat {
        guard let clip = videoSongs(for: song).first else { return aspect }
        let choice = MusicVideoStore.choice(for: clip.id)
        let video = choice.videoID.map { id in choice.candidates?.first { $0.id == id } }
            ?? choice.candidates?.first { $0.isBlocked != true }
        guard let id = choice.videoID ?? video?.id, let saved = MusicVideoBars.saved(for: id) else { return aspect }
        let box = CGFloat(video?.aspect ?? 16 / 9)
        let crop = Self.picture(saved.content, aspect: saved.aspect, inBoxOf: box)
        guard crop.height > 0 else { return aspect }
        let shape = box * crop.width / crop.height
        return Self.looksAlike(shape, aspect) ? aspect : shape
    }

    /// Too close to be worth moving the frame: the video fills it.
    private static func looksAlike(_ a: CGFloat, _ b: CGFloat) -> Bool {
        abs(a - b) <= 0.04 * max(a, b)
    }

    /// The frame takes a neighbour's shape (as it slides in).
    func takeShape(of song: Song) {
        guard shownSongID != nil, carries(into: song) else { return }
        let shape = carriedShape(for: song)
        if shape != aspect { aspect = shape }
    }

    /// The swipe led nowhere: the video's own again.
    func takeOwnShape() {
        if !isCarrying, !Self.looksAlike(aspect, shownAspect) { aspect = shownAspect }
    }

    /// When the carried video was first ready to be seen, still unmeasured.
    private var measuringSince: Date?

    /// A video never seen before is measured under the card (its black
    /// bars), so that its frame moves once at most.
    private var isMeasuring: Bool {
        guard isCarrying, mergeTiming == nil, let videoID, MusicVideoBars.saved(for: videoID) == nil,
              barSamples.count < Self.quickSamples else { return false }
        guard let since = measuringSince else {
            measuringSince = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in self?.showIfReady() }
            return true
        }
        guard Date().timeIntervalSince(since) > 1.25 else { return true }
        // Too dark to tell: at least the file's own shape.
        if nativeAspect == nil { nativeAspect = barSamples.last?.aspect }
        return false
    }
    private static let quickSamples = 3

    /// A swipe goes towards this song.
    func prepareCarry(for song: Song?) {
        guard let song, shownSongID != nil, shownSongID != song.id, fullScreen == nil, carries(into: song) else { return }
        let aspect = carriedShape(for: song)
        guard preparedStill?.id != song.id || preparedStill?.aspect != aspect else { return }
        let renderer = ImageRenderer(content: MusicVideoCarryPage(song: song, size: MusicVideoCarryCard.canvas(aspect: aspect)))
        renderer.scale = 3
        renderer.isOpaque = true
        preparedStill = renderer.uiImage.map { (song.id, aspect, $0) }
    }
    /// A song changed out of the app with its video on: the one playing on
    /// the way back shows its own.
    private var carriesOnReturn = false
    /// The song is about to change by a swipe: its card came in with it.
    private var swipedAt = Date.distantPast

    func noteSwipe() { swipedAt = Date() }

    /// Whether the song's video follows the one shown (one that was looked
    /// for and has none goes straight to its cover).
    func carries(into song: Song) -> Bool {
        guard MusicVideoFeature.carriesOn, MusicVideoFeature.isAvailable else { return false }
        if song.isMade, clipSong(for: song) == nil { return false }
        return videoSongs(for: song).allSatisfy { part in
            let choice = MusicVideoStore.choice(for: part.id)
            if let id = choice.videoID { return LocalMusicVideo.isLocal(id) ? LocalMusicVideo.exists(id) : !youTubeIsPaused }
            guard !youTubeIsPaused else { return false }
            guard let found = choice.candidates, !found.isEmpty else { return true }
            return found.first { $0.isBlocked != true }.map { $0.score >= YouTubeSearch.acceptedScore } ?? false
        }
    }

    /// Just before the song changes, so that everything drawn for the new
    /// one already has the video's shape: nothing moves on screen.
    func carry(into song: Song?) {
        // Out of the app (the AirPods, the lock screen), the views only
        // hear of it on the way back, too late to know a video was on.
        if !appIsActive, let song { setSong(song) }
        guard let song, song.id != self.song?.id, shownSongID != nil, shownSongID != song.id,
              fullScreen == nil, !isInPictureInPicture, morphOutStart == nil, appIsActive, carries(into: song) else { return }
        let swiped = Date().timeIntervalSince(swipedAt) < 1
        // The last picture stays under the card as it fades in.
        if !isCarrying, !swiped { carrier.cover(with: still) }
        // Swiped to, the page is there a frame or two before the card is
        // over it. Otherwise nothing lies under: it showed around the edges.
        carryStill = nil
        measuringSince = nil
        if swiped {
            takeShape(of: song)
            prepareCarry(for: song)
            carryStill = preparedStill.flatMap { $0.id == song.id ? $0.image : nil }
            dropStillOnceLanded(for: song.id)
        }
        preparedStill = nil
        carriedFromID = self.song?.id
        carriedSongID = song.id
        morphStart = nil
        morphPending = false
        boost()
        carrier.showCard(for: song, aspect: aspect, animated: !swiped, still: carryStill)
        updateHolds()
        shownSongID = song.id
        revision += 1
        if colors != nil { colors = nil }
        NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
    }

    /// The still goes once the card has been over it a moment: the page can
    /// take longer to draw than any fixed delay.
    private func dropStillOnceLanded(for id: UUID, landed: Int = 0, tries: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.shownSongID == id, self.carryStill != nil else { return }
            let onScreen = self.carrier.superview.map { $0.bounds.contains(self.carrier.center) } ?? false
            let landed = onScreen && self.carrier.alpha > 0.9 ? landed + 1 : 0
            guard landed >= 3 || tries > 20 else {
                self.dropStillOnceLanded(for: id, landed: landed, tries: tries + 1)
                return
            }
            self.carryStill = nil
            self.revision += 1
            self.updateHolds()
            NotificationCenter.default.post(name: Self.frameDidChange, object: nil)
        }
    }

    /// Its video plays: the card gives way, and the frame takes its shape.
    private func endCarry() {
        carriedSongID = nil
        // The still stays until the video is over it: ready at once, it can
        // be a screen away yet (see `dropStillOnceLanded`).
        updateHolds()
        carrier.uncover(at: 0)
        carrier.hideCard(after: 0)
        boost()
        carrier.setNeedsLayout()
        if !Self.looksAlike(aspect, shownAspect) {
            withAnimation(.spring(duration: 0.6, bounce: 0.12)) { aspect = shownAspect }
        }
        revision += 1
        NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
    }

    /// No video after all: the card fades over the cover coming back.
    private func dropCarry() {
        guard isCarrying else { return }
        if carrier.alpha > 0.01, morphOutStart == nil { fadeOutCarrier() } else { setShown(nil) }
    }

    /// The song full screen carried on into, while its video comes.
    private var bridgedSongID: UUID?

    private func carriesFullScreen(into song: Song) -> Bool {
        guard let fullScreen, fullScreen.canBridge, MusicVideoFeature.isAvailable, !youTubeIsPaused else { return false }
        // A mashup whose clip was never picked asks first.
        return !song.isMade || clipSong(for: song) != nil
    }

    /// Its video won't come (none found, failed to load): back to the
    /// player. Judged once the current step is through (a search follows
    /// an unload, a load an end of loading).
    private func checkBridge() {
        guard bridgedSongID != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let id = self.bridgedSongID, self.shownSongID != id else { return }
            let waits = self.song?.id == id && self.wantedSongID == id
                && (self.isSearching || (self.isLoadingVideo && self.videoID != nil))
            guard !waits else { return }
            self.bridgedSongID = nil
            self.closeFullScreen()
        }
    }

    /// The song whose video is asked for (a tap on the cover, or the
    /// setting); the others play with their cover.
    @Published private(set) var wantedSongID: UUID?
    /// Put back to its cover by hand: stays so until another song.
    private var hiddenSongID: UUID?

    func isWanted(for song: Song?) -> Bool {
        song != nil && song?.id == wantedSongID
    }

    private func autoWants(_ song: Song) -> Bool {
        guard MusicVideoFeature.isAvailable, song.id != hiddenSongID else { return false }
        // A mashup whose clip was never picked: asked on a touch.
        if song.isMade, clipSong(for: song) == nil { return false }
        switch MusicVideoAutoMode.current {
        case .off: return false
        case .associated: return videoSongs(for: song).allSatisfy { MusicVideoStore.choice(for: $0.id).videoID != nil }
        case .always: return videoSongs(for: song).allSatisfy { MusicVideoStore.choice(for: $0.id).videoID != nil } || isPlayerPresented
        }
    }

    /// A tap on the cover: its video (found first if need be), or back to
    /// the cover.
    func toggle(for song: Song) {
        guard MusicVideoFeature.isAvailable, song.id == self.song?.id, song.remix == nil || clipSong(for: song) != nil else { return }
        // A mashup: which of its two songs' clips, asked each time it's
        // turned on (straight to the one left if the other is gone).
        if let origin = song.mashup, wantedSongID != song.id {
            let sides = [MashupClipSide.vocals, .music].filter { MashupLibrary.song(of: origin, side: $0) != nil }
            if sides.count == 2 {
                asksMashupClip = song
            } else if let side = sides.first {
                showMashupClip(side, for: song)
            }
            return
        }
        // Asked for, but it never came (the cover still there, nothing
        // loading): a tap tries again rather than doing nothing.
        if wantedSongID == song.id, shownSongID != song.id, !isLoadingVideo, !isSearching {
            stalledRetryID = nil
            endYouTubePause()
            unload()
            reload()
            revision += 1
            return
        }
        if wantedSongID == song.id {
            wantedSongID = nil
            carriesOnReturn = false
            hiddenSongID = song.id
            morphOut()
        } else {
            wantedSongID = song.id
            hiddenSongID = nil
            endYouTubePause()
            reload()
        }
        revision += 1
        MotionArtworkState.shared.refresh(for: song)
    }

    /// Back to the cover: the video grows back into the square and fades
    /// over it while the cover returns, then stops.
    private func morphOut() {
        searchTask?.cancel()
        if isSearching { isSearching = false }
        endLoading()
        guard shownSongID != nil, carrier.alpha > 0.01 else {
            unloadAfterGrace()
            return
        }
        fadeOutCarrier()
    }

    private func fadeOutCarrier() {
        morphStart = nil
        morphOutRect = carrier.frame
        morphOutStart = CACurrentMediaTime()
        Self.haptic()
        setShown(nil)
        vpLog("morph out from \(morphOutRect)")
        updateFollowing()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self else { return }
            self.morphOutStart = nil
            if self.wantedSongID != self.song?.id || self.wantedSongID == nil { self.unloadAfterGrace() } else { self.rehost(); self.tick() }
        }
    }

    /// Closed by mistake, maybe: the clip plays on unseen and silent a few
    /// seconds, so a tap back brings it at once.
    private var graceUnload: DispatchWorkItem?

    private func unloadAfterGrace() {
        graceUnload?.cancel()
        guard videoID != nil else { unload(); return }
        setAudible(false)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.graceUnload = nil
            if self.wantedSongID == nil || self.wantedSongID != self.song?.id { self.unload() }
        }
        graceUnload = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: item)
    }

    /// The next song's clip looked up while this one plays.
    private var prefetchTask: Task<Void, Never>?
    private var prefetchedSongID: UUID?

    private func prefetchNext() {
        let player = MusicPlayerService.shared
        let index = player.currentIndex + 1
        guard player.queue.indices.contains(index) else { return }
        let next = player.queue[index]
        guard next.id != prefetchedSongID, next.id != song?.id else { return }
        let missing = videoSongs(for: next).filter {
            let choice = MusicVideoStore.choice(for: $0.id)
            return choice.videoID == nil && choice.candidates?.isEmpty != false
        }
        guard !missing.isEmpty else { return }
        prefetchedSongID = next.id
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            // Not on the clip's first seconds.
            try? await Task.sleep(for: .seconds(3))
            for part in missing {
                guard let self, !Task.isCancelled else { return }
                _ = try? await self.search(nil, for: part)
            }
            // The next song's page follows (its card, or its cover).
            self?.revision += 1
        }
    }

    // MARK: Full screen

    /// VibePod's own full screen: the video alone on black, the song's
    /// sound and controls (no system player, which took the sound over).
    @Published private(set) var isFullScreen = false {
        didSet { showsFullScreen = isFullScreen }
    }
    /// Read on every display-link frame, without `Published`'s lookup.
    private var showsFullScreen = false
    private var fullScreen: MusicVideoFullScreenController?

    /// Where the video goes: full screen first, then the player's cover (or
    /// the lyrics' small one), else the mini player's.
    private var wantedRole: MusicVideoHostView.Role {
        if showsFullScreen { return .fullScreen }
        return isPlayerPresented ? (isSuppressed ? .compact : .large) : .mini
    }

    /// The cover's place it goes back to, in this view's space (the same
    /// window only).
    fileprivate func returnFrame(in view: UIView) -> (frame: CGRect, radius: CGFloat)? {
        let role: MusicVideoHostView.Role = isPlayerPresented ? (isSuppressed ? .compact : .large) : .mini
        guard let host = hosts.values.compactMap(\.view).last(where: { $0.role == role && $0.window === view.window }),
              host.bounds.width > 0, Self.opacity(of: host) > 0.02 || host.alpha == 0 else { return nil }
        return (host.convert(host.bounds, to: view), host.layer.cornerRadius)
    }

    func enterFullScreen() {
        // Over the page of the cover's place (not the menu's preview the
        // video may be in, which is going away).
        let role: MusicVideoHostView.Role = isPlayerPresented ? (isSuppressed ? .compact : .large) : .mini
        guard shownSongID != nil, !isCarrying, fullScreen == nil,
              let place = hosts.values.compactMap(\.view).last(where: { $0.role == role && $0.window != nil }) ?? (carrier.superview != nil ? target : nil),
              let container = Self.container(of: place) else { return }
        let start: (frame: CGRect, radius: CGFloat)? = carrier.alpha > 0.5
            ? (carrier.superview.map { $0.convert(carrier.frame, to: container) } ?? carrier.frame, carrier.cornerRadius) : nil
        let controller = MusicVideoFullScreenController(start: start)
        fullScreen = controller
        isFullScreen = true
        // In the video's own window (moved to another, a web view goes
        // blank a moment and shows a still meanwhile). Free to turn once
        // open: held sideways, it opens upright, then turns.
        controller.present(in: container)
        Self.haptic()
    }

    /// Asked by the full screen once it has flown back.
    fileprivate func fullScreenDidClose() {
        fullScreen = nil
        bridgedSongID = nil
        isFullScreen = false
        OrientationLock.isVideoFullScreen = false
        rehost()
    }

    /// Full screen rotating: the video is moved with the rotation's own
    /// animation instead of chasing it frame by frame.
    fileprivate var holdsFollow = false {
        didSet { if !holdsFollow { boost() } }
    }

    /// The video put on its full screen place's model values: inside an
    /// animation, it moves with it, on the render server, instead of
    /// chasing it a frame late (with `holdsFollow` set meanwhile).
    @discardableResult
    fileprivate func placeCarrier(over host: MusicVideoHostView, shift: CGPoint = .zero) -> Bool {
        if target !== host { rehost() }
        guard let container = carrier.superview, host.superview === container, shownSongID != nil else { return false }
        if let below = host.carrierBelow, below.superview === container,
           container.subviews.firstIndex(of: carrier).map({ $0 + 1 }) != container.subviews.firstIndex(of: below) {
            container.insertSubview(carrier, belowSubview: below)
        }
        animateCarrier(to: host.frame, radius: host.layer.cornerRadius, alpha: host.alpha, shift: shift, role: .fullScreen)
        return true
    }

    /// Inside the screen's turn animation: the video goes to its place's
    /// new frame with that animation, on the render server, held there
    /// until `endTurnAlong()`.
    func turnAlong(to host: MusicVideoHostView, shift: CGPoint) {
        if target !== host { rehost() }
        guard !isFullScreen, target === host, shownSongID != nil, morphOutStart == nil,
              let container = carrier.superview, Self.container(of: host) === container else { return }
        var alpha = CGFloat(1)
        var view: UIView? = host
        while let current = view, current !== container {
            if current.isHidden { alpha = 0; break }
            alpha *= current.alpha
            view = current.superview
        }
        let frame = host.convert(host.bounds, to: container)
        let scale = host.bounds.width > 0 ? frame.width / host.bounds.width : 1
        // Seen all along: no fade in from a hidden frame.
        if carrier.alpha < alpha { UIView.performWithoutAnimation { carrier.alpha = alpha } }
        animateCarrier(to: frame, radius: host.layer.cornerRadius * scale, alpha: alpha, shift: shift, role: host.role)
        holdsFollow = true
        turnsAlong = true
    }

    private var turnsAlong = false

    func endTurnAlong() {
        guard turnsAlong else { return }
        turnsAlong = false
        breath = nil
        if !isFullScreen { holdsFollow = false }
    }

    /// The cover growing or shrinking (played, paused), in progress.
    private var breath: UUID?

    /// Inside the cover's growing animation: the video goes along on the
    /// render server. Followed frame by frame, it stayed behind when a song
    /// starting (or its video loading) held the main thread.
    func breatheAlong() -> UUID? {
        guard !holdsFollow || breath != nil, let host = target, host.role == .large,
              host.window != nil, host.bounds.width > 1 else { return nil }
        turnAlong(to: host, shift: .zero)
        guard turnsAlong else { return nil }
        let id = UUID()
        breath = id
        return id
    }

    /// Over (`id`'s, or whichever is in progress: the page is dragged, the
    /// video goes elsewhere): followed again, from where it's seen.
    func endBreath(_ id: UUID? = nil) {
        guard breath != nil, id == nil || id == breath else { return }
        carrier.stopMoving()
        endTurnAlong()
    }

    /// Resized once, at once (a web view resized inside an animation goes
    /// blank until it draws again), then brought from where it's seen by
    /// a transform alone, which the current animation carries.
    private func animateCarrier(to target: CGRect, radius: CGFloat, alpha: CGFloat, shift: CGPoint, role: MusicVideoHostView.Role) {
        let seen = (carrier.layer.presentation()?.frame ?? carrier.frame).offsetBy(dx: shift.x, dy: shift.y)
        let seenRadius = carrier.layer.presentation() != nil ? carrier.cornerRadius : radius
        UIView.performWithoutAnimation {
            // Full screen or turning: not cut to a page's region.
            carrier.setRegion(nil)
            carrier.transform = .identity
            if !carrier.frame.isApproximately(target) {
                carrier.frame = target
                carrier.layoutIfNeeded()
            }
            guard target.width > 0, target.height > 0, seen.width > 0, seen.height > 0 else { return }
            let scale = CGSize(width: seen.width / target.width, height: seen.height / target.height)
            carrier.transform = CGAffineTransform(translationX: seen.midX - target.midX, y: seen.midY - target.midY)
                .scaledBy(x: scale.width, y: scale.height)
            carrier.cornerRadius = seenRadius / max(0.01, (scale.width + scale.height) / 2)
        }
        carrier.transform = .identity
        carrier.cornerRadius = radius
        carrier.alpha = alpha
        carrier.setShadow(width: target.width, role: role)
    }

    /// No video anymore (another song without one, the cover asked for).
    private func closeFullScreen() {
        fullScreen?.close()
    }

    /// The frame the video element lives in, for native full screen.
    private var videoFrame: WKFrameInfo?
    /// Imported videos' pages loaded (each one a new address).
    private var localLoads = 0
    /// An imported video's frame being drawn from its file.
    private var isDrawingLocalFrame = false

    /// The video in the system's own floating window.
    @Published private(set) var isInPictureInPicture = false

    /// Into its floating window. False when the clip can't go there (not
    /// playing yet, an ad).
    @discardableResult
    func startPictureInPicture() -> Bool {
        guard hasWebView, let videoFrame, hasPlayed, !isAd else { return false }
        webView.evaluateJavaScript("window.vp_pip && vp_pip(); 0", in: videoFrame, in: .page) { _ in }
        return true
    }

    /// Asked from the video's menu: the picker of another video.
    @Published var picksAnotherVideo = false

    private var morphOutStart: CFTimeInterval?
    private var morphOutRect: CGRect = .zero

    static func haptic() {
        let generator = UIImpactFeedbackGenerator(style: .soft)
        generator.impactOccurred(intensity: 0.75)
    }

    /// The feature or the key changed: what's playing follows.
    func refresh() {
        if let song, wantedSongID != song.id, autoWants(song) { wantedSongID = song.id }
        reload()
        revision += 1
    }

    func choose(_ candidate: MusicVideoCandidate, for song: Song, byHand: Bool = false, reloads: Bool = true) {
        pickedByHand = byHand
        var choice = MusicVideoStore.choice(for: song.id)
        choice.isOn = true
        choice.videoID = candidate.id
        // An imported video is the song's own: in step from its start.
        let isImported = LocalMusicVideo.isLocal(candidate.id)
        choice.offset = isImported ? 0 : nil
        choice.hasOutro = isImported ? false : nil
        choice.isKept = byHand || isImported ? true : nil
        MusicVideoStore.setChoice(choice, for: song.id)
        revision += 1
        MotionArtworkState.shared.refresh(for: song)
        if reloads, let current = self.song, song.id == current.id || isPartOfCurrent(song) {
            // Picked in the sheet: shown.
            wantedSongID = current.id
            hiddenSongID = nil
            videoID = nil
            mergeTiming = nil
            reload()
        }
    }

    /// Nil goes back to the guess.
    func setOffset(_ value: TimeInterval?, for song: Song) {
        var choice = MusicVideoStore.choice(for: song.id)
        choice.offset = value
        MusicVideoStore.setChoice(choice, for: song.id)
        if song.id == self.song?.id || (song.id == clipSongID && mergeTiming == nil) {
            offset = value ?? currentGuess(for: song, choice: choice)
            lastSeek = .distantPast
            tick()
        } else if isPartOfCurrent(song), var timing = mergeTiming, let current = self.song,
                  let part = videoSongs(for: current).firstIndex(where: { $0.id == song.id }) {
            timing.offsets[part] = value ?? currentGuess(for: song, choice: choice)
            mergeTiming = timing
            offset = timing.offset(of: leadPart)
            lastSeek = .distantPast
            tick()
        }
        revision += 1
    }

    func offset(for song: Song) -> TimeInterval {
        let choice = MusicVideoStore.choice(for: song.id)
        return choice.offset ?? currentGuess(for: song, choice: choice)
    }

    private func currentGuess(for song: Song, choice: MusicVideoChoice) -> TimeInterval {
        detectedStart(for: song, choice: choice) ?? lengthGuess(for: song, choice: choice)
    }

    private func lengthGuess(for song: Song, choice: MusicVideoChoice) -> TimeInterval {
        // All the extra at the end: the picture starts with the song.
        if choice.hasOutro == true { return 0 }
        let video = choice.candidates?.first { $0.id == choice.videoID }
        return MusicVideoStore.guessedOffset(video: video?.duration ?? 0, song: song.duration)
    }

    /// The start found in the captions or chapters, unless it's within a
    /// second of the lengths' guess: a clip that already lines up (a 1:36
    /// song in a 1:37 clip) isn't moved by captions a little early or late.
    private func detectedStart(for song: Song, choice: MusicVideoChoice) -> TimeInterval? {
        guard let start = choice.detectedStart else { return nil }
        return abs(start - lengthGuess(for: song, choice: choice)) > 1 ? start : nil
    }

    /// Where the start in use was found (nil: the lengths' guess).
    func detectedSource(for song: Song) -> MusicVideoDetection.Source? {
        let choice = MusicVideoStore.choice(for: song.id)
        return detectedStart(for: song, choice: choice) == nil ? nil : choice.detectedSource
    }

    /// How much longer the clip runs than the song.
    private func extraLength(for song: Song, choice: MusicVideoChoice) -> TimeInterval {
        let listed = choice.candidates?.first { $0.id == choice.videoID }?.duration ?? 0
        let playing = song.id == self.song?.id && videoID == choice.videoID && videoDuration > 0 ? videoDuration : 0
        let duration = playing > 0 ? playing : listed
        guard duration > 0, song.duration > 0 else { return 0 }
        return duration - song.duration
    }

    func hasOutro(for song: Song) -> Bool {
        showsOutro(song, MusicVideoStore.choice(for: song.id))
    }

    /// Set by hand, or read from the found start: more clip after the song
    /// than before it.
    private func showsOutro(_ song: Song, _ choice: MusicVideoChoice) -> Bool {
        if let hasOutro = choice.hasOutro { return hasOutro }
        guard let start = detectedStart(for: song, choice: choice) else { return false }
        return extraLength(for: song, choice: choice) - start > start + 1
    }

    /// The sheet's length: the intro's (where the song starts in the
    /// clip), or the outro's (what's left after it ends).
    func partLength(for song: Song) -> TimeInterval {
        let choice = MusicVideoStore.choice(for: song.id)
        let start = offset(for: song)
        guard showsOutro(song, choice) else { return start }
        return max(0, (extraLength(for: song, choice: choice) - start) * 10).rounded() / 10
    }

    func setPartLength(_ value: TimeInterval, for song: Song) {
        let choice = MusicVideoStore.choice(for: song.id)
        setOffset(showsOutro(song, choice) ? extraLength(for: song, choice: choice) - value : value, for: song)
    }

    /// The same length, read as an intro or an outro (a guess stays one).
    func setHasOutro(_ hasOutro: Bool, for song: Song) {
        var choice = MusicVideoStore.choice(for: song.id)
        guard showsOutro(song, choice) != hasOutro else { return }
        let length = partLength(for: song)
        let isSet = choice.offset != nil
        choice.hasOutro = hasOutro
        MusicVideoStore.setChoice(choice, for: song.id)
        if isSet { setPartLength(length, for: song) } else { setOffset(nil, for: song) }
    }

    private var detecting = Set<String>()

    /// Once per video: where the song starts in it, from its captions or
    /// chapters. A start set by hand stays.
    private func detectTiming(for song: Song, videoID: String) {
        guard MusicVideoStore.choice(for: song.id).detection?.videoID != videoID else { return }
        let key = "\(song.id.uuidString)|\(videoID)"
        guard detecting.insert(key).inserted else { return }
        let input = MusicVideoAligner.Input(videoID: videoID, title: song.title, duration: song.duration, lines: Self.syncedLines(of: song))
        Task { [weak self] in
            let found = await MusicVideoAligner.detect(input)
            guard let self else { return }
            self.detecting.remove(key)
            var choice = MusicVideoStore.choice(for: song.id)
            guard choice.videoID == videoID else { return }
            choice.detection = found
            MusicVideoStore.setChoice(choice, for: song.id)
            if choice.offset == nil { self.setOffset(nil, for: song) } else { self.revision += 1 }
        }
    }

    /// The song's synced lyrics, in song time.
    private static func syncedLines(of song: Song) -> [(time: TimeInterval, text: String)] {
        guard let url = song.resolvedLyricsFileURL(), let lyrics = LRCParser.parse(url: url), lyrics.hasTimedLyrics else { return [] }
        return lyrics.lines.filter { !$0.isInstrumentalGap }.map { ($0.time - lyrics.offset, $0.text) }
    }

    /// A new search (the sheet's), kept for the song.
    func search(_ query: String?, for song: Song) async throws -> [MusicVideoCandidate] {
        // The backup key takes over once the main one runs out for the day;
        // past the keys (none, all spent or refused), YouTube's own search.
        let keys = HiddenSettings.keylessYouTubeSearch ? [] : MusicVideoFeature.searchKeys
        var searched: [MusicVideoCandidate]?
        var keyError: Error?
        for key in keys {
            do {
                searched = try await YouTubeSearch.candidates(for: song, query: query, key: key)
                break
            } catch MusicVideoError.quota {
                // Spent for the day: the next one first until it resets.
                MusicVideoFeature.markSpent(key)
                keyError = MusicVideoError.quota
            } catch {
                keyError = error
            }
        }
        if searched == nil {
            do {
                searched = try await YouTubeSearch.keylessCandidates(for: song, query: query)
            } catch {
                throw keyError ?? error
            }
        } else if let fromKey = searched, !YouTubeSearch.hasPick(fromKey),
                  let more = try? await YouTubeSearch.keylessCandidates(for: song, query: query) {
            // The API's search ranks worse than YouTube's own and leaves
            // some videos out: nothing good there, YouTube's own too.
            searched = YouTubeSearch.merged(fromKey, more)
        }
        // Still nothing: the artist's other channels, by name (YouTube's
        // own search, which costs no quota).
        if query == nil, var all = searched, !YouTubeSearch.hasPick(all) {
            let title = YouTubeSearch.cleanTitle(song.title)
            for name in MusicVideoChannels.names(for: MusicVideoChannels.artist(of: song)).prefix(3) {
                guard let more = try? await YouTubeSearch.keylessCandidates(for: song, query: "\(name) \(title)") else { continue }
                all = YouTubeSearch.merged(all, more)
                if YouTubeSearch.hasPick(all) { break }
            }
            // With its year: a thin search ("Jonathan Mann The Pitch")
            // can leave the song's own video out.
            if !YouTubeSearch.hasPick(all), song.year > 1900,
               let more = try? await YouTubeSearch.keylessCandidates(for: song, query: "\(YouTubeSearch.query(for: song)) \(song.year)") {
                all = YouTubeSearch.merged(all, more)
            }
            searched = all
        }
        var found = searched ?? []
        var choice = MusicVideoStore.choice(for: song.id)
        // Videos already found blocked stay marked.
        let blocked = Set((choice.candidates ?? []).filter { $0.isBlocked == true }.map(\.id))
        found = found.map { candidate in
            var candidate = candidate
            if blocked.contains(candidate.id) { candidate.isBlocked = true }
            return candidate
        }
        // An imported video stays listed, first; the chosen one stays listed.
        let imported = choice.candidates?.filter { LocalMusicVideo.isLocal($0.id) } ?? []
        let kept = choice.candidates?.first { $0.id == choice.videoID && !LocalMusicVideo.isLocal($0.id) && !found.map(\.id).contains($0.id) }
        choice.candidates = imported + found + (kept.map { [$0] } ?? [])
        MusicVideoStore.setChoice(choice, for: song.id)
        revision += 1
        return choice.candidates ?? []
    }

    private func reload() {
        searchTask?.cancel()
        // A mashup plays one of its songs' clips: none until one is picked.
        guard let song, MusicVideoFeature.isAvailable, wantedSongID == song.id, let clip = clipSong(for: song) else {
            if morphOutStart == nil { unload() }
            return
        }
        graceUnload?.cancel()
        graceUnload = nil
        if youTubeIsPaused, !LocalMusicVideo.isLocal(MusicVideoStore.choice(for: clip.id).videoID) {
            if morphOutStart == nil { unload() }
            if isPlayerPresented { showYouTubePaused() }
            return
        }
        // Two clips play together only from YouTube.
        if song.mashup == nil, let merge = Self.merge(of: song),
           !merge.parts.contains(where: { LocalMusicVideo.isLocal(MusicVideoStore.choice(for: $0.song.id).videoID) }) {
            clipTiming = .plain
            clipSongID = nil
            reloadMerged(song, merge: merge)
            return
        }
        let timing = clipTiming(for: song)
        let moved = timing != clipTiming
        clipTiming = timing
        clipSongID = clip.id
        let choice = MusicVideoStore.choice(for: clip.id)
        if let id = choice.videoID {
            // An imported video gone (deleted, or the song came from
            // another device): the cover.
            if LocalMusicVideo.isLocal(id), !LocalMusicVideo.exists(id) {
                if morphOutStart == nil { unload() }
                return
            }
            let video = choice.candidates?.first { $0.id == id }
            offset = offset(for: clip)
            if !LocalMusicVideo.isLocal(id) { detectTiming(for: clip, videoID: id) }
            embedAspect = CGFloat(video?.aspect ?? 16 / 9)
            if id != videoID || mergeTiming != nil {
                mergeTiming = nil
                load(id, durationHint: video?.duration ?? 0)
            } else if moved {
                // The same clip in another song's time (a mashup and its song).
                lastSeek = .distantPast
                tick()
            }
            return
        }
        // Already looked up ahead (while the one before played): no wait.
        if let found = choice.candidates, !found.isEmpty {
            if let best = found.first(where: { $0.isBlocked != true }), best.score >= YouTubeSearch.acceptedScore {
                choose(best, for: clip)
            } else {
                unload()
                show(YouTubeSearch.missingMessage(found, for: clip))
            }
            return
        }
        // First time on for this song: find its clip.
        unload(keepsCarry: true)
        isSearching = true
        // The card has its own spinner.
        if !isCarrying { show(String(localized: "Looking for the music video…"), for: nil) }
        searchTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.song?.id == song.id { self.isSearching = false } }
            do {
                let found = try await self.search(nil, for: clip)
                guard !Task.isCancelled, self.song?.id == song.id else { return }
                if let best = found.first(where: { $0.isBlocked != true }), best.score >= YouTubeSearch.acceptedScore {
                    self.message = nil
                    self.choose(best, for: clip)
                } else {
                    self.dropCarry()
                    self.show(YouTubeSearch.missingMessage(found, for: clip))
                }
            } catch {
                guard !Task.isCancelled, self.song?.id == song.id else { return }
                self.dropCarry()
                self.show((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// Both parts' clips (each found first if need be), then one page
    /// playing the two.
    private func reloadMerged(_ song: Song, merge: SongMerge) {
        let parts = merge.parts.map(\.song)
        let choices = parts.map { MusicVideoStore.choice(for: $0.id) }
        let ids = choices.compactMap(\.videoID)
        if ids.count == 2 {
            let videos = zip(ids, choices).map { id, choice in choice.candidates?.first { $0.id == id } }
            let layout = merge.layout
            let timing = MergeTiming(
                ids: ids,
                starts: merge.parts.map(\.start),
                offsets: parts.map { offset(for: $0) },
                durations: videos.map { $0?.duration ?? 0 },
                aspects: videos.map { CGFloat($0?.aspect ?? 16 / 9) },
                secondAt: layout.secondAt,
                overlap: layout.overlap,
                isCut: merge.transition == .cut)
            guard timing != mergeTiming || videoID == nil else { return }
            mergeTiming = timing
            leadPart = timing.mix(at: MusicPlayerService.shared.preciseCurrentTime) >= 0.5 ? 1 : 0
            offset = timing.offset(of: leadPart)
            embedAspect = timing.aspects[leadPart]
            load(ids[leadPart], durationHint: timing.durations[leadPart])
            return
        }
        unload(keepsCarry: true)
        isSearching = true
        if !isCarrying { show(String(localized: "Looking for the music videos…"), for: nil) }
        searchTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.song?.id == song.id { self.isSearching = false } }
            do {
                for (part, choice) in zip(parts, choices) where choice.videoID == nil {
                    var found = choice.candidates ?? []
                    if found.isEmpty { found = try await self.search(nil, for: part) }
                    guard !Task.isCancelled, self.song?.id == song.id else { return }
                    guard let best = found.first(where: { $0.isBlocked != true }), best.score >= YouTubeSearch.acceptedScore else {
                        self.dropCarry()
                        self.show(String(localized: "No music video found for “\(part.title)”. Touch and hold the cover, then Wrong Video/Timing?, to pick one."))
                        return
                    }
                    self.choose(best, for: part, reloads: false)
                }
                guard !Task.isCancelled, self.song?.id == song.id else { return }
                self.message = nil
                self.isSearching = false
                self.reload()
            } catch {
                guard !Task.isCancelled, self.song?.id == song.id else { return }
                self.dropCarry()
                self.show((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// The second clip takes over (or the first, on a seek back): the
    /// picture's crop, shape and colors become its own.
    private func setLead(_ part: Int) {
        guard let timing = mergeTiming, part != leadPart else { return }
        leadPart = part
        let id = timing.ids[part]
        videoID = id
        offset = timing.offset(of: part)
        videoDuration = timing.durations[part]
        embedAspect = timing.aspects[part]
        isAd = false
        barSamples = []
        isSamplingBars = false
        if let saved = MusicVideoBars.saved(for: id) {
            content = saved.content
            nativeAspect = saved.aspect
        } else {
            content = BarSample.full
            nativeAspect = nil
        }
        if aspect != shownAspect, !isCarrying { withAnimation(.smooth(duration: 0.5)) { aspect = shownAspect } }
        carrier.setNeedsLayout()
        lastFrameImage = nil
        loadThumbnailColors(id)
        framesFast = true
        updateFramePace(captureNow: true)
        NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
    }

    private func show(_ text: String, for seconds: Double? = 4) {
        messageTask?.cancel()
        withAnimation(.smooth) { message = text }
        // Long enough to read it all.
        guard let seconds = seconds.map({ max($0, Double(text.count) / 15) }) else { return }
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth) { self?.message = nil }
        }
    }

    // MARK: Playing

    private func load(_ id: String, durationHint: TimeInterval, keepsStill: Bool = false) {
        startWaitSince = nil
        lastReplyAt = Date()
        lastAdvanceAt = Date()
        signInAskedAt = nil
        pendingFailure?.cancel()
        setAudible(false)
        webView.alpha = 0
        let reloads = keepsStill && id == videoID
        if !reloads {
            thumbnailImage = nil
            lastFrameImage = nil
        } else if let still {
            carrier.cover(with: still)
            adoptedAt = Date()
        }
        videoID = id
        videoDuration = durationHint
        isReady = false
        hasPlayed = false
        firstPlayedAt = nil
        isInSync = false
        isAd = false
        barSamples = []
        isSamplingBars = false
        if let saved = MusicVideoBars.saved(for: id) {
            content = saved.content
            nativeAspect = saved.aspect
        } else {
            content = BarSample.full
            nativeAspect = nil
        }
        // From one video to the next, the frame holds until it plays.
        if aspect != shownAspect, !isCarrying { aspect = shownAspect }
        carrier.setNeedsLayout()
        framesFast = true
        boost()
        lastSeek = .distantPast
        // A clip takes some 2 to 3 seconds to start: it starts that far on,
        // and is in step (or a quick seek within what it loaded away).
        let startsAhead: TimeInterval = MusicPlayerService.shared.isPlaying ? 2.5 : 0
        let start = max(0, Int(videoTime(at: MusicPlayerService.shared.preciseCurrentTime + startsAhead).rounded()))
        appliedRate = 1
        let html: String
        if let timing = mergeTiming {
            let (a, b) = timing.targets(at: MusicPlayerService.shared.preciseCurrentTime + startsAhead)
            html = Self.mergedPage(ids: timing.ids, starts: [max(0, Int(a.rounded())), max(0, Int(max(b, timing.starts[1] + timing.offsets[1]).rounded()))])
        } else {
            html = Self.page(videoID: id, start: start)
        }
        if LocalMusicVideo.isLocal(id), mergeTiming == nil {
            // On the device: no loading wait to make up for.
            localLoads += 1
            let time = max(0, videoTime(at: MusicPlayerService.shared.preciseCurrentTime + 0.2))
            if let page = LocalMusicVideo.pageURL(for: id, start: time, load: localLoads) {
                webView.loadFileURL(page, allowingReadAccessTo: LocalMusicVideo.folder)
            }
        } else {
            webView.loadHTMLString(html, baseURL: Self.origin)
        }
        startTimers()
        // The cover stays until the video truly plays; it loads meanwhile,
        // out of sight.
        if !reloads {
            if !isCarrying { setShown(nil) }
            startLoading()
        }
        parkCarrier()
        NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
        if !reloads { loadThumbnailColors(id) }
        updateHolds()
    }

    private func unload(keepsCarry: Bool = false) {
        graceUnload?.cancel()
        graceUnload = nil
        endLoading()
        checkBridge()
        setAudible(false)
        if hasWebView { webView.alpha = 0 }
        if !isCarrying { setShown(nil) } else if !keepsCarry { dropCarry() }
        stopTimers()
        mergeTiming = nil
        if videoID != nil {
            videoID = nil
            isReady = false
            webView.loadHTMLString("<html><body style='background:#000'></body></html>", baseURL: nil)
        }
    }

    private func startTimers() {
        stopTimers()
        // Started again on the way back.
        guard appIsActive else { return }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { MusicVideoPlayer.shared.tick() }
        }
        colorTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
            MainActor.assumeIsolated { MusicVideoPlayer.shared.sampleFrame() }
        }
    }

    private func stopTimers() {
        tickTimer?.invalidate()
        colorTimer?.invalidate()
        tickTimer = nil
        colorTimer = nil
    }

    private var hostIsVisible: Bool {
        hasWebView && webView.window != nil
    }

    /// A web view plays only in a window: before any place shows the
    /// video, it waits in one, unseen.
    private func parkCarrier() {
        guard carrier.window == nil else { return }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return }
        carrier.alpha = 0
        window.addSubview(carrier)
        carrier.frame = CGRect(x: 0, y: 0, width: 16, height: 9)
    }

    /// Played and drawn, a picture of it in hand: the video takes the
    /// cover's place (the cover morphs into its shape).
    private var retriedID: String?

    /// YouTube's "sign in to confirm you're not a bot", seen in this load.
    private var signInAskedAt: Date?
    private var pendingFailure: Task<Void, Never>?

    /// Until then, no video is loaded: YouTube holds back every one on
    /// this connection (each try would only fail, and be one more), and no
    /// video is marked as unplayable for it.
    private static let pausedKey = "musicVideoYouTubePausedUntil"
    private var youTubePausedUntil: Date? = UserDefaults.standard.object(forKey: MusicVideoPlayer.pausedKey) as? Date

    private var youTubeIsPaused: Bool {
        youTubePausedUntil.map { $0 > Date() } ?? false
    }

    private func youTubeAsksSignIn() {
        let until = Date().addingTimeInterval(20 * 60)
        youTubePausedUntil = until
        UserDefaults.standard.set(until, forKey: Self.pausedKey)
        vpLog("YouTube asks to sign in: videos paused 20 min")
        unload()
        showYouTubePaused()
    }

    /// A touch on the cover is a deliberate try: one, past the pause (it
    /// comes back at once if YouTube still holds its videos back).
    private func endYouTubePause() {
        guard youTubePausedUntil != nil else { return }
        youTubePausedUntil = nil
        UserDefaults.standard.removeObject(forKey: Self.pausedKey)
    }

    private func showYouTubePaused() {
        show(String(localized: "YouTube is holding back videos on this network for now. Try again later or without a VPN."), for: 6)
    }

    private func showIfReady() {
        // Only when wanted: on the way back to the cover it still plays a
        // moment, and must not come back over it.
        guard let song, shownSongID != song.id || isCarrying, wantedSongID == song.id, morphOutStart == nil,
              hasPlayed, !isAd, still != nil,
              isInSync || Date().timeIntervalSince(firstPlayedAt ?? .distantFuture) > 2.5,
              !isMeasuring else { return }
        vpLog("ready: shown")
        prefetchNext()
        if isCarrying {
            endCarry()
        } else {
            morphStart = nil
            morphPending = true
            setShown(song.id)
            rehost()
        }
        endLoading()
        // It plays: kept for this song from now on.
        for part in videoSongs(for: song) {
            var choice = MusicVideoStore.choice(for: part.id)
            guard let chosen = choice.videoID, mergeTiming?.ids.contains(chosen) ?? (chosen == videoID), choice.isKept != true else { continue }
            choice.isKept = true
            MusicVideoStore.setChoice(choice, for: part.id)
        }
        // The background takes the video's colors once the cover has
        // morphed: both at once, the move stutters.
        lastColorsAt = .distantPast
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, let still = self.still else { return }
            self.updateColors(from: still)
        }
    }

    /// While the video loads (the cover still there): a word at the top.
    @Published private(set) var isLoadingVideo = false {
        didSet { checkBridge() }
    }

    private func startLoading() {
        loadingGeneration += 1
        isLoadingVideo = true
        if !isCarrying { show(String(localized: "Loading the music video…"), for: nil) }
        watchLoading()
    }

    private var loadWatch: DispatchWorkItem?
    /// The clip already loaded again once for being stuck.
    private var stalledRetryID: String?
    /// Since when the page, ready, has been asked to play and hasn't yet.
    private var startWaitSince: Date?
    /// Fresh pages made for each clip that was slow to start.
    private var startRetries: [String: Int] = [:]
    /// A clip plays within some 4 s of its page loading; past this, it is
    /// stuck.
    private static let slowStart: TimeInterval = 6
    /// When the page last answered a tick, and when its picture last moved.
    private var lastReplyAt = Date.distantPast
    private var lastAdvanceAt = Date.distantPast

    /// YouTube now and then sits loading at a clip's start for some twenty
    /// seconds (and a page back from a long while away may never start),
    /// where it otherwise plays within 4 s: a fresh page then starts at
    /// once. Twice at most for a clip, until it plays.
    private func restartsSlowStart(_ id: String) -> Bool {
        let now = Date()
        // An ad before the clip isn't a stall, nor a clip waiting for the
        // song to play.
        guard !hasPlayed, !isAd, MusicPlayerService.shared.isPlaying, hostIsVisible, appIsActive,
              let song, wantedSongID == song.id, !youTubeIsPaused else {
            startWaitSince = nil
            return false
        }
        let since = startWaitSince ?? now
        startWaitSince = since
        guard now.timeIntervalSince(since) > Self.slowStart, startRetries[id, default: 0] < 2 else { return false }
        startRetries[id, default: 0] += 1
        vpLog("slow start: fresh page")
        renewWebView()
        load(id, durationHint: videoDuration, keepsStill: shownSongID != nil && !isCarrying)
        return true
    }

    /// Not playing after a while (a page that never started, a stalled
    /// stream): loaded once more, then back to the cover with a word, a
    /// tap on it trying again.
    private func watchLoading() {
        loadWatch?.cancel()
        let id = videoID
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let song = self.song, let id, self.videoID == id,
                  self.wantedSongID == song.id, self.shownSongID != song.id || self.isCarrying else {
                // Nothing left to wait for: never a word stuck on screen.
                self.endLoading()
                return
            }
            self.vpLog("stalled: ready \(self.isReady) played \(self.hasPlayed) ad \(self.isAd) still \(self.still != nil)")
            // Fresh pages already tried for a slow start: no use for one more.
            if self.stalledRetryID != id, self.startRetries[id, default: 0] == 0 {
                self.stalledRetryID = id
                self.renewWebView()
                self.load(id, durationHint: self.videoDuration)
            } else {
                self.unload()
                self.isLoadingVideo = false
                self.show(String(localized: "The music video didn't load. Tap the cover to try again."))
            }
        }
        loadWatch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 14, execute: work)
    }

    private var loadingGeneration = 0

    private func endLoading() {
        loadWatch?.cancel()
        loadWatch = nil
        guard isLoadingVideo else { return }
        messageTask?.cancel()
        withAnimation(.smooth) { message = nil }
        // The spinner stays while the word slides away (else a warning
        // sign shows for an instant).
        loadingGeneration += 1
        let generation = loadingGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.loadingGeneration == generation, self.message == nil else { return }
            self.isLoadingVideo = false
        }
    }

    /// The seek bar moved: the video follows it at once (not the other
    /// way round, for a moment).
    func playerDidSeek() {
        guard !isFollowing else { return }
        userSeekedAt = Date()
        lastSeek = .distantPast
        tick()
    }

    private var isFollowing = false
    private var userSeekedAt = Date.distantPast
    private var lastPlayingAt = Date.distantPast
    private var lastVideoTime: TimeInterval = 0
    private var appIsActive = UIApplication.shared.applicationState != .background
    /// Back from the lock screen: reloaded if it doesn't play again soon.
    private var resumeDeadline: Date?
    private var wasMusicPlaying = false
    /// The clip's sound is the one heard (the file plays on, silent, as
    /// the clock for the lyrics and the seek bar).
    private(set) var isAudible = false

    /// When the video last moved to another place (its cover lifts once
    /// it has played a moment there).
    private var adoptedAt = Date.distantPast

    private func uncoverIfDrawn() {
        // A page started afresh catches up with the song under its last
        // frame: lifted once in step (or after a while, whatever happens).
        guard isPlayingNow, Date().timeIntervalSince(adoptedAt) > 0.5, carrier.covers,
              isInSync || Date().timeIntervalSince(firstPlayedAt ?? .distantFuture) > 2.5 else { return }
        vpLog("uncover")
        carrier.uncover()
    }

    private func tick() {
        guard let id = videoID, !restartsSlowStart(id) else { return }
        guard isReady else { return }
        let player = MusicPlayerService.shared
        let reachable = hostIsVisible && appIsActive
        let now = Date()
        // The music starts again after a pause: the clip must follow within
        // a moment, or it gets a fresh page (a paused page often stays stuck).
        if player.isPlaying, !wasMusicPlaying, hasPlayed, shownSongID != nil {
            resumeDeadline = now.addingTimeInterval(LocalMusicVideo.isLocal(id) ? 1.2 : 2.5)
        }
        wasMusicPlaying = player.isPlaying
        // Shown, playing, but the page no longer answers (back from a
        // long while away): a fresh one, its last frame shown meanwhile.
        if shownSongID != nil, hasPlayed, reachable, player.isPlaying, now.timeIntervalSince(lastReplyAt) > 6 {
            vpLog("page not answering: fresh page")
            renewWebView()
            load(id, durationHint: videoDuration, keepsStill: true)
            return
        }
        // Just after a seek of the bar (or while the file is heard), the
        // video follows the file; otherwise the file follows the video.
        let videoFollows = true
        var target = videoTime(at: player.preciseCurrentTime)
        applyRate()
        let play = reachable && (player.isPlaying || !hasPlayed)
        let canSeek = videoFollows && now.timeIntervalSince(lastSeek) > 1.2
        let free = false
        var script = "window.vp_tick ? vp_tick(\(target), \(play), \(canSeek), \(free)) : null"
        if let timing = mergeTiming {
            let time = player.preciseCurrentTime
            let mix = timing.mix(at: time)
            let (a, b) = timing.targets(at: time)
            let lead = mix >= 0.5 ? 1 : 0
            setLead(lead)
            target = lead == 1 ? b : a
            // The second clip waits, paused where it comes in, until just before.
            let bRest = max(0, timing.starts[1] + timing.offsets[1])
            let bWakes = time > timing.secondAt - 2
            script = "window.vp_tick2 ? vp_tick2(\(a), \(b), \(mix), \(bWakes), \(bRest), \(play), \(canSeek), \(free)) : null"
        }
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            MainActor.assumeIsolated {
                guard let self, self.videoID == id, let values = result as? [Double], values.count >= 4 else { return }
                let (time, state, zone, seeked) = (values[0], Int(values[1]), Int(values[2]), values[3] > 0)
                let now = Date()

                if seeked { self.lastSeek = now }
                self.isInSync = state == 1 && !seeked && abs(time - target) < 0.35
                self.lastReplyAt = now
                if abs(time - self.lastVideoTime) > 0.05 || state != 1 { self.lastAdvanceAt = now }
                self.lastVideoTime = time
                if state == 1, time > 0 {
                    if !self.hasPlayed { self.firstPlayedAt = now; self.startRetries[id] = nil }
                    self.hasPlayed = true
                    self.lastPlayingAt = now
                    self.resumeDeadline = nil
                }
                // A short stall keeps the clip; a long one hands back to the file.
                let stalled = state == 3 && now.timeIntervalSince(self.lastPlayingAt) > 1.5
                let going = state == 1 || (state == 3 && !stalled) || (state == 2 && self.hasPlayed && !player.isPlaying)
                self.isPlayingNow = state == 1
                self.showIfReady()
                self.uncoverIfDrawn()
                _ = (going, zone, reachable)
                self.updateVideoAlpha()

                // Shown, but stuck while the song plays: buffering, or its
                // picture frozen though it says it plays (back from a while
                // away). A fresh page: the same one again rarely got better.
                let local = LocalMusicVideo.isLocal(id)
                let buffering = state != 1 && now.timeIntervalSince(self.lastPlayingAt) > (local ? 2 : 6)
                let frozen = state == 1 && !self.isAd && now.timeIntervalSince(self.lastAdvanceAt) > (local ? 1.5 : 4)
                if self.shownSongID != nil, self.resumeDeadline == nil, reachable, player.isPlaying, self.hasPlayed,
                   zone == 1, buffering || frozen, now.timeIntervalSince(self.lastSeek) > (local ? 2 : 6) {
                    self.vpLog("stuck while shown (state \(state), frozen \(frozen)): fresh page")
                    self.renewWebView()
                    self.load(id, durationHint: self.videoDuration, keepsStill: true)
                    self.lastPlayingAt = now
                    return
                }
                if let deadline = self.resumeDeadline, now > deadline, player.isPlaying {
                    self.resumeDeadline = nil
                    self.renewWebView()
                    self.load(id, durationHint: self.videoDuration, keepsStill: true)
                }
            }
        }
    }

    /// The rate last asked of the video (a new page starts at 1).
    private var appliedRate: Double = 1

    /// A mashup's voice sped up or slowed to the music: its clip plays as
    /// fast (set on the video itself, any rate; it keeps it).
    private func applyRate() {
        let rate = mergeTiming == nil ? clipTiming.rate(at: MusicPlayerService.shared.preciseCurrentTime) : 1
        guard rate != 1 || appliedRate != 1, let videoFrame else { return }
        appliedRate = rate
        webView.evaluateJavaScript("window.vp_rate && vp_rate(\(rate)); 0", in: videoFrame, in: .page) { _ in }
    }

    /// The file ended before the clip: the clip plays on to its end.
    private var holdsEnd = false

    /// Asked when the file ends: true while the clip still has more.
    func holdsSongEnd() -> Bool {
        // The library's sound plays: the song ends when the file does.
        false
    }

    private func setAudible(_ audible: Bool) {
        guard audible != isAudible else { return }
        isAudible = audible
        if !audible { holdsEnd = false }
        // A quick cross-fade between the file and the clip.
        MusicPlayerService.shared.setVideoAudible(audible)
    }

    private var wentAwayAt: Date?

    @objc private func appDidEnterBackground() {
        // In its own window: it keeps following the song, out of the app.
        guard !isInPictureInPicture else { return }
        appIsActive = false
        wentAwayAt = Date()
        // Nothing to follow out of sight: no ticks keeping the page (and
        // its seeks after the song) busy while the music plays on.
        stopTimers()
        updateFollowing()
        // The page stops in the background: the file takes over, in time.
        setAudible(false)
        if hasWebView { webView.evaluateJavaScript("window.vp_pause && vp_pause()") }
    }

    @objc private func appWillEnterForeground() {
        appIsActive = true
        if carriesOnReturn {
            carriesOnReturn = false
            if let song, wantedSongID != song.id, hiddenSongID != song.id, carries(into: song) {
                wentAwayAt = nil
                wantedSongID = song.id
                reload()
                revision += 1
                MotionArtworkState.shared.refresh(for: song)
                return
            }
        }
        lastPlayingAt = Date()
        lastReplyAt = Date()
        lastAdvanceAt = Date()
        if videoID != nil { startTimers() }
        updateFollowing()
        // A while away, the page is often frozen (or its process gone):
        // a fresh one, where the song is, its last frame shown meanwhile.
        // A local file reloads in an instant: always fresh. A YouTube page
        // after more than a few seconds away.
        if let away = wentAwayAt, let id = videoID,
           LocalMusicVideo.isLocal(id) || Date().timeIntervalSince(away) > 8 {
            wentAwayAt = nil
            resumeDeadline = nil
            startRetries[id] = nil
            renewWebView()
            load(id, durationHint: videoDuration, keepsStill: true)
            return
        }
        wentAwayAt = nil
        resumeDeadline = videoID == nil ? nil : Date().addingTimeInterval(2.5)
        tick()
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated {
            // Not one already replaced (back from a while away).
            guard let id = videoID, hasWebView, webView === self.webView else { return }
            load(id, durationHint: videoDuration, keepsStill: true)
        }
    }

    /// While the clip is on, it is the cover: everywhere, playing or not.
    private func setShown(_ id: UUID?) {
        guard shownSongID != id else { return }
        if carriedSongID != nil {
            carriedSongID = nil
            carryStill = nil
            // Gone once the fade over the cover is through.
            carrier.hideCard(after: 0.5)
            carrier.uncover(at: 0.5)
        }
        if id == nil, bridgedSongID == nil { closeFullScreen() }
        if let id, id == bridgedSongID {
            bridgedSongID = nil
            fullScreen?.endBridge()
        }
        withAnimation(.spring(duration: 0.6, bounce: 0.12)) { shownSongID = id }
        revision += 1
        updateFollowing()
        follow()
        if id == nil {
            // After the morph back to the cover, not during it.
            let delay = morphOutStart == nil ? 0 : 0.75
            let video = videoID
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.shownSongID == nil, delay == 0 || self.videoID == video else { return }
                self.thumbnailImage = nil
                if self.colors != nil { self.colors = nil }
            }
        }
        NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
    }

    /// The picture shows once its first frame has played (the clip's still
    /// stands in until then), and steps aside during an ad.
    private func updateVideoAlpha() {
        let alpha: CGFloat = hasPlayed && !isAd ? 1 : 0
        updateHolds()
        guard hasWebView, webView.alpha != alpha else { return }
        UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.webView.alpha = alpha
        }
        if alpha == 1 { sampleFrame() }
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            // YouTube's frame (not our page) holds the video element.
            // Two clips (a merged song): only the one in front is heard from.
            if type == "ad" || type == "frame", mergeTiming != nil, let id = videoID,
               message.frameInfo.request.url?.absoluteString.contains(id) == false { return }
            if type == "ad" || type == "frame", !message.frameInfo.isMainFrame { videoFrame = message.frameInfo }
            // An imported video plays in the page itself.
            if type == "ready", message.frameInfo.isMainFrame, LocalMusicVideo.isLocal(videoID) { videoFrame = message.frameInfo }
            switch type {
            case "ready":
                isReady = true
                if let duration = body["duration"] as? Double, duration > 0 { videoDuration = duration }
                tick()
            case "ad":
                isAd = body["ad"] as? Bool ?? false
                updateVideoAlpha()
            case "pip":
                let on = body["on"] as? Bool ?? false
                guard on != isInPictureInPicture else { return }
                isInPictureInPicture = on
                // Closed while the app is away: what going away does.
                if !on, UIApplication.shared.applicationState == .background { appDidEnterBackground() }
            case "pipPlay":
                // Its window's play and pause play and pause the song.
                guard isInPictureInPicture, let playing = body["playing"] as? Bool,
                      playing != MusicPlayerService.shared.isPlaying else { return }
                MusicPlayerService.shared.togglePlayPause()
            case "signIn":
                signInAskedAt = Date()
            case "error":
                failed(code: body["code"] as? Int ?? 0, part: body["part"] as? Int)
            case "size":
                guard let width = body["width"] as? Double, let height = body["height"] as? Double, width > 0, height > 0 else { return }
                applyNativeShape(CGFloat(width / height))
            case "frame":
                // Not mid-morph: the decoding and the redraws it brings stutter it.
                guard morphStart == nil, morphOutStart == nil, !morphPending else { return }
                guard let id = videoID, let url = body["data"] as? String else { return }
                // Decoded away from the main thread: never a hitch mid-animation.
                Task { [weak self] in
                    let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                        guard let comma = url.firstIndex(of: ","),
                              let data = Data(base64Encoded: String(url[url.index(after: comma)...])),
                              let image = UIImage(data: data) else { return nil }
                        return image.preparingForDisplay() ?? image
                    }.value
                    guard let self, let image, self.videoID == id else { return }
                    self.adoptFrame(image)
                }
            default:
                break
            }
        }
    }

    /// Not playable here (embedding off, age-restricted, removed): the
    /// next good candidate, else the cover with a word.
    private func failed(code: Int, part: Int? = nil, checked: Bool = false) {
        guard let current = self.song, var id = videoID else { return }
        if LocalMusicVideo.isLocal(id) {
            unload()
            show(String(localized: "The imported video can’t be played."))
            return
        }
        // YouTube's sign-in check reports as "not embeddable" too: its
        // screen shows in its frame a moment after the error.
        if code == 101 || code == 150, !checked {
            let loaded = id
            pendingFailure?.cancel()
            pendingFailure = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                guard let self, !Task.isCancelled, self.videoID == loaded else { return }
                self.failed(code: code, part: part, checked: true)
            }
            return
        }
        if let asked = signInAskedAt, Date().timeIntervalSince(asked) < 30 {
            youTubeAsksSignIn()
            return
        }
        var song = current.isMade ? (clipSong(for: current) ?? current) : current
        if let part, let timing = mergeTiming, timing.ids.indices.contains(part) {
            id = timing.ids[part]
            song = videoSongs(for: current)[part]
        }
        var choice = MusicVideoStore.choice(for: song.id)
        // Only for good (removed, private, not embeddable) and never a
        // video kept: a passing error tries the same one again, once.
        let forGood = [100, 101, 150].contains(code)
        let blocked = code == 101 || code == 150
        if blocked, let index = choice.candidates?.firstIndex(where: { $0.id == id }) {
            choice.candidates?[index].isBlocked = true
            MusicVideoStore.setChoice(choice, for: song.id)
            revision += 1
        }
        let candidates = choice.candidates ?? []
        let after = candidates.drop { $0.id != id }.dropFirst().filter { $0.isBlocked != true }
        let kept = pickedByHand || choice.isKept == true || choice.offset != nil
        if !forGood, retriedID != id {
            retriedID = id
            if let lead = videoID { load(lead, durationHint: videoDuration, keepsStill: true) }
        } else if forGood, !kept, let next = after.first(where: { $0.score >= YouTubeSearch.acceptedScore }) {
            choose(next, for: song)
        } else if blocked {
            let time = max(0, Int(videoTime(at: MusicPlayerService.shared.preciseCurrentTime).rounded()))
            let link = URL(string: "https://www.youtube.com/watch?v=\(id)" + (time > 0 ? "&t=\(time)s" : ""))
            unload()
            // Stays a while: something to do with it.
            show(String(localized: "Its owner only lets this video play on YouTube. Touch and hold the cover, then Wrong Video/Timing?, to pick another."), for: 15)
            messageLink = link
        } else {
            unload()
            show(String(localized: "This video can't be played in VibePod (error \(code)). Touch and hold the cover, then Wrong Video/Timing?, to pick another."))
        }
    }

    // MARK: Hosts

    func attach(_ host: MusicVideoHostView) {
        hosts[ObjectIdentifier(host)] = Weak(view: host)
        rehost()
    }

    func detach(_ host: MusicVideoHostView) {
        hosts[ObjectIdentifier(host)] = nil
        rehost()
    }

    /// One video, one place: a flying cover first (it carries the playing
    /// video along), else where the cover is on screen right now.
    func rehost() {
        boost()
        endBreath()
        hosts = hosts.filter { $0.value.view != nil }
        let visible = hosts.values.compactMap(\.view).filter { $0.window != nil }
        let wanted = wantedRole
        // A flying cover carries the video; else where the cover is.
        // Full screen first (a menu's preview may still be fading out).
        let full = isFullScreen ? visible.last { $0.role == .fullScreen } : nil
        let flies = full == nil && visible.contains { $0.role == .flight }
        var host: MusicVideoHostView? = full ?? visible.last { $0.role == .flight }
        if host == nil { host = visible.last { $0.role == wanted && Self.opacity(of: $0) > 0.02 } }
        if host == nil, staysPut(before: wanted) { host = target }
        if host == nil { host = visible.last { $0.role == wanted } }
        if host == nil, let target, visible.contains(where: { $0 === target }), Self.opacity(of: target) > 0.02 { host = target }
        if host == nil { host = visible.first { Self.opacity(of: $0) > 0.02 } }
        // While one flies, the places it leaves and reaches show nothing
        // (like the real covers under a flying one).
        for view in hosts.values.compactMap(\.view) {
            view.alpha = flies && view.role != .flight ? 0 : 1
        }
        vpLog("rehost -> \(host.map { "\($0.role)" } ?? "nil") visible=\(visible.map { "\($0.role)" }) window=\(host?.window.map { "\(type(of: $0))" } ?? "-") carrierWindow=\(carrier.window.map { "\(type(of: $0))" } ?? "-")")
        target = host
        updateHolds()
        moveCarrier(to: host)
        updateFollowing()
        follow()
        tick()
    }

    /// Only one picture at a time: the place shows the clip's still until
    /// the video itself draws, then nothing (the video alone, over it).
    private func updateHolds() {
        let drawn = hasPlayed && !isAd
        for view in hosts.values.compactMap(\.view) {
            view.holds = (view === target && !drawn)
                || (carryStill != nil && (view === target || view.role == .large || view.role == .compact))
        }
    }

    /// The window's top view holding the place: the video lies over it
    /// (sheets and menus, in views of their own, stay above).
    fileprivate static func container(of view: UIView) -> UIView? {
        guard let window = view.window else { return nil }
        if let host = view as? MusicVideoHostView, host.carriesInside { return host }
        // Full screen: the view holding its controls (the window may wrap
        // it in views of its own, which would put the video over them and
        // keep it from turning with them).
        if let host = view as? MusicVideoHostView, let below = host.carrierBelow?.superview, host.isDescendant(of: below) {
            return below
        }
        var current: UIView = view
        while let parent = current.superview, parent !== window { current = parent }
        return current.superview === window ? current : nil
    }

    /// The place wanted may not show yet (the lyrics, hidden until their
    /// transition starts): the video stays where it is seen meanwhile.
    /// Into the place's window (the player has one of its own): black
    /// there until it draws again, so its last frame covers it meanwhile.
    private func moveCarrier(to host: MusicVideoHostView?) {
        // Fading out over the cover it left: it stays put, wherever its
        // place went (else it jumps behind the player and vanishes).
        guard morphOutStart == nil,
              let host, let container = Self.container(of: host), carrier.superview !== container else { return }
        let changesWindow = carrier.window !== container.window
        if let below = host.carrierBelow, below.superview === container {
            container.insertSubview(carrier, belowSubview: below)
        } else if let front = VideoFrontLayer.current, front.superview === container {
            container.insertSubview(carrier, belowSubview: front)
        } else {
            container.addSubview(carrier)
        }
        // Playing, it draws on from one window to the other, not a frame
        // missed: a still over it froze it for most of a second each time
        // the player closed. Otherwise it may be blank until it draws.
        if changesWindow, still != nil, !(isPlayingNow && hasPlayed) { carrier.cover(with: still) }
        adoptedAt = Date()
        lastSeek = .distantPast
        vpLog("move carrier -> \(host.role) in \(type(of: container))")
    }

    /// Where the video is seen right now, on its cover: a flight leaving
    /// the cover starts exactly there.
    func shownFrame(in view: UIView) -> CGRect? {
        guard shownSongID != nil, morphOutStart == nil, target?.role == .large,
              carrier.alpha > 0.5, let container = carrier.superview, container.window === view.window else { return nil }
        return container.convert(carrier.frame, to: view)
    }

    private func retarget() {
        // This runs every display-link frame: the places are walked in
        // place, nothing gathered.
        let wanted = wantedRole
        var wantedPlace: MusicVideoHostView?
        var flies = false
        for host in hosts.values {
            guard let view = host.view, view.window != nil else { continue }
            if view.role == .flight { flies = true }
            if view.role == wanted { wantedPlace = view }
        }
        guard showsFullScreen || !flies else { return }
        // The place wanted as soon as it's there (it may still be fading
        // in); else the first one most in sight (walked only then).
        var best = wantedPlace
        if best == nil {
            var bestOpacity: CGFloat = 0.02
            for host in hosts.values {
                guard let view = host.view, view.window != nil else { continue }
                let opacity = Self.opacity(of: view)
                if opacity > bestOpacity {
                    best = view
                    bestOpacity = opacity
                }
            }
        }
        guard let best, best !== target else { return }
        if Self.opacity(of: best) <= 0.02, staysPut(before: wanted) { return }
        vpLog("retarget \(target.map { "\($0.role)" } ?? "nil") -> \(best.role)")
        target = best
        moveCarrier(to: best)
        updateHolds()
    }

    /// Between the cover page and the lyrics, the place to reach isn't seen
    /// yet and the flight is about to start: the video stays where it is
    /// seen, else it vanished for a few frames.
    private func staysPut(before wanted: MusicVideoHostView.Role) -> Bool {
        guard wanted == .compact || wanted == .large,
              let target, target.role == .compact || target.role == .large,
              target.role != wanted, target.window != nil else { return false }
        return Self.opacity(of: target) > 0.02
    }

    private var morphStart: CFTimeInterval?
    /// Shown, the cover's place not laid out yet: the fade starts there.
    private var morphPending = false

    private static func easeInOut(_ x: Double) -> CGFloat {
        CGFloat(x * x * (3 - 2 * x))
    }

    /// SwiftUI's `.spring(duration: 0.6, bounce: 0.12)`, the cover's.
    private static func coverSpring(_ t: CFTimeInterval) -> CGFloat {
        guard t > 0 else { return 0 }
        let omega = 2 * Double.pi / 0.6
        let zeta = 1 - 0.12
        let omegaD = omega * (1 - zeta * zeta).squareRoot()
        let decay = exp(-zeta * omega * t)
        return CGFloat(1 - decay * (cos(omegaD * t) + zeta * omega / omegaD * sin(omegaD * t)))
    }

    private let logStart = Date()
    /// Debug traces, off: printing costs on the hot paths.
    private static let logs = false
    func vpLog(_ text: @autoclosure () -> String) {
        guard Self.logs else { return }
        print("VPDBG \(String(format: "%.3f", Date().timeIntervalSince(logStart))) \(text())")
    }

    private static func opacity(of view: UIView) -> CGFloat {
        var opacity = CGFloat(1)
        var current: UIView? = view
        while let v = current {
            if v.isHidden { return 0 }
            opacity *= v.alpha
            current = v.superview
        }
        return opacity
    }

    private func updateFollowing() {
        let follows = (target != nil && isShowing || morphOutStart != nil) && appIsActive
        if follows {
            watchTouches(in: carrier.window)
            watchTouches(in: target?.window)
        }
        if follows, displayLink == nil {
            let link = CADisplayLink(target: self, selector: #selector(follow))
            link.preferredFrameRateRange = Self.followRate
            link.add(to: .main, forMode: .common)
            displayLink = link
            followsSlowly = false
            lastMotionAt = CACurrentMediaTime()
        } else if !follows, let link = displayLink {
            followsSlowly = false
            updateFramePace(captureNow: false)
            link.invalidate()
            displayLink = nil
        }
    }

    /// The video over its place: the place's frame and opacity on screen
    /// right now (mid-animation included), its corners.
    @objc private func follow() {
        let now = CACurrentMediaTime()
        if let start = morphOutStart {
            boost()
            let t = CACurrentMediaTime() - start
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            carrier.frame = morphOutRect
            carrier.alpha = 1 - Self.easeInOut(min(1, max(0, t - 0.05) / 0.34))
            CATransaction.commit()
            return
        }
        if holdsFollow { return }
        retarget()
        // A place just added isn't drawn yet (no presentation until the
        // next commit): the video stays as it is meanwhile, not hidden.
        if let target, target.window != nil, isShowing, target.layer.presentation() == nil,
           let container = carrier.superview, Self.container(of: target) === container {
            return
        }
        guard let target, target.window != nil, isShowing,
              let container = carrier.superview, Self.container(of: target) === container,
              let place = target.layer.presentation(), let base = container.layer.presentation() else {
            if carrier.alpha != 0 {
                vpLog("follow hides: target=\(target.map { "\($0.role)" } ?? "nil") inWindow=\(target?.window != nil) sameContainer=\(target.map { Self.container(of: $0) === carrier.superview } ?? false)")
                carrier.alpha = 0
                lastMotionAt = now
            }
            slowDownIfIdle(at: now)
            return
        }
        // A flight just added has no size on screen until the next commit:
        // the video stays where it is seen meanwhile, not shrunk to nothing.
        if target.role == .flight, place.bounds.width < 1 {
            vpLog("follow waits: flight not laid out")
            return
        }
        var frame = place.convert(place.bounds, to: base)
        var opacity = CGFloat(1)
        var layer: CALayer? = place
        while let current = layer, current !== base {
            // A fade in flight is read where it's seen; a plain change
            // (a cover shown again) at once: the presentation only gets
            // it at the next commit, a blank frame for the video.
            let model = current.model()
            if model.isHidden { opacity = 0; break }
            if current.opacity == model.opacity {
                opacity *= CGFloat(model.opacity)
            } else {
                let fades = model.animationKeys()?.contains { $0.localizedCaseInsensitiveContains("opacity") } ?? false
                opacity *= CGFloat(fades ? current.opacity : model.opacity)
            }
            layer = current.superlayer
        }
        let radius = place.cornerRadius * (place.bounds.width > 0 ? frame.width / place.bounds.width : 1)
        // Just shown: the video starts as the square cover (filling it)
        // and eases into its rectangle with the cover's own spring, fading
        // in over it.
        // Just shown: the video fades in as the cover's middle band (it
        // never zooms) while the cover around it folds away with its
        // spring.
        if morphPending {
            let wanted = wantedRole
            if target.role == wanted || target.role == .flight {
                morphPending = false
                morphStart = CACurrentMediaTime()
                Self.haptic()
            } else {
                opacity = 0
            }
        }
        if let start = morphStart {
            let t = CACurrentMediaTime() - start
            if t > 1 { morphStart = nil }
            opacity *= Self.easeInOut(min(1, t / 0.32))
        }
        // The player's banners stay in front of the video.
        let below = target.carrierBelow.flatMap { $0.superview === container ? $0 : nil }
            ?? VideoFrontLayer.current.flatMap { $0.superview === container ? $0 : nil }
        let ordered = below.map { b in container.subviews.firstIndex(of: carrier).map { $0 + 1 } == container.subviews.firstIndex(of: b) } ?? (container.subviews.last === carrier)
        let region = Self.region(around: target, carrierFrame: frame, base: base)
        let changed = !ordered || !carrier.frame.isApproximately(frame)
            || abs(carrier.alpha - opacity) > 0.001 || abs(carrier.cornerRadius - radius) > 0.01
            || region != carrier.region
        guard changed || morphStart != nil || morphPending else {
            slowDownIfIdle(at: now)
            return
        }
        // Moving: full rate from the very next frame.
        lastMotionAt = now
        if followsSlowly { boost() }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !ordered {
            if let below { container.insertSubview(carrier, belowSubview: below) } else { container.bringSubviewToFront(carrier) }
        }
        if carrier.transform != .identity { carrier.transform = .identity }
        if !carrier.frame.isApproximately(frame) { carrier.frame = frame }
        if abs(carrier.alpha - opacity) > 0.001 { carrier.alpha = opacity }
        carrier.cornerRadius = radius
        carrier.setShadow(width: frame.width, role: target.role)
        carrier.setRegion(region)
        CATransaction.commit()
        vpLog("placed \(target.role) \(frame) alpha=\(opacity)")
    }

    /// The region a place's pages are cut to (see `MusicVideoClip`), in the
    /// carrier's space once at `frame`: the video, drawn over everything,
    /// is cut the same way as it swipes.
    private static func region(around host: UIView, carrierFrame frame: CGRect, base: CALayer) -> MusicVideoCarrier.Region? {
        var view = host.superview
        while let current = view {
            if let clipping = current as? MusicVideoClipping {
                guard let clip = clipping.videoClip, let layer = current.layer.presentation() else { return nil }
                let bounds = layer.bounds
                // Far above and below: only the sides cut.
                let local = CGRect(x: bounds.midX + clip.shift - clip.width / 2, y: bounds.minY - 600,
                                   width: clip.width, height: bounds.height + 1200)
                let rect = layer.convert(local, to: base).offsetBy(dx: -frame.minX, dy: -frame.minY)
                return MusicVideoCarrier.Region(rect: rect, fade: clip.fade, fadesMaxX: clip.fadesMaxX)
            }
            view = current.superview
        }
        return nil
    }

    // MARK: Colors and shape

    /// Clip stills kept on disk: the next time, there at once.
    private static func stillURL(for id: String) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let folder = caches.appendingPathComponent("MusicVideoStills", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("\(id).jpg")
    }

    private func loadThumbnailColors(_ id: String) {
        if LocalMusicVideo.isLocal(id) {
            // Its frame saved when it was imported.
            guard let data = try? Data(contentsOf: LocalMusicVideo.stillURL(for: id)), let still = UIImage(data: data) else { return }
            thumbnailImage = still
            NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
            Task { [weak self] in
                let palette = await Task.detached(priority: .utility) { Song.playerUIColors(from: still) }.value
                guard let self, self.videoID == id else { return }
                if self.colors == nil, self.shownSongID != nil, !self.isCarrying { self.colors = palette }
            }
            return
        }
        if let url = Self.stillURL(for: id), let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
            thumbnailImage = image
            NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
        }
        Task { [weak self] in
            // The clip's own 16:9 stills (hq/sd ones are 4:3, cropped):
            // the large one when there is one, else the medium one.
            var still: UIImage?
            // A frame picked from the video itself (the default ones are
            // often a close-up chosen by the channel).
            for name in ["hq720_1", "mq1", "mqdefault"] {
                guard let url = URL(string: "https://i.ytimg.com/vi/\(id)/\(name).jpg"),
                      let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let image = UIImage(data: data), image.size.width > 200 else { continue }
                still = image
                if let file = Self.stillURL(for: id) { try? data.write(to: file) }
                break
            }
            guard let still else { return }
            let palette = await Task.detached(priority: .utility) { Song.playerUIColors(from: still) }.value
            guard let self, self.videoID == id else { return }
            self.thumbnailImage = still
            NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
            if self.colors == nil, self.shownSongID != nil, !self.isCarrying { self.colors = palette }
        }
    }

    /// A small picture of the frame on screen: its colors for the
    /// background, and black bars, left out of the shape.
    private var lastCanvasFrameAt = Date.distantPast
    private var lastColorsAt = Date.distantPast

    /// The background follows the video's own colors, a few seconds at a
    /// time (scene to scene, not frame to frame).
    private func updateColors(from frame: UIImage) {
        guard shownSongID != nil, !isCarrying, Date().timeIntervalSince(lastColorsAt) > 3 else { return }
        lastColorsAt = Date()
        let id = videoID
        Task { [weak self] in
            let palette = await Task.detached(priority: .utility) { Song.playerUIColors(from: frame) }.value
            guard let self, self.videoID == id, self.shownSongID != nil, !self.isCarrying else { return }
            self.colors = palette
        }
    }

    /// A frame of the video on screen: from its page, or for an imported
    /// video, from its file.
    private func adoptFrame(_ image: UIImage) {
        lastFrameImage = image
        lastCanvasFrameAt = Date()
        sampleBars(image)
        updateFramePace(captureNow: false)
        updateColors(from: lastFrame ?? image)
        NotificationCenter.default.post(name: Self.frameDidChange, object: nil)
    }

    private func sampleFrame() {
        if let id = videoID, LocalMusicVideo.isLocal(id) {
            // Its page's picture can't be read back: drawn from the file, at
            // the pace its page would send it.
            guard !isDrawingLocalFrame, Date().timeIntervalSince(lastCanvasFrameAt) > (framesFast ? 0.35 : 1.5),
                  isPlayingNow, appIsActive, morphStart == nil, morphOutStart == nil, !morphPending else { return }
            isDrawingLocalFrame = true
            let file = LocalMusicVideo.fileURL(for: id), time = lastVideoTime
            Task { [weak self] in
                let image = await LocalMusicVideo.frame(of: file, at: time, maxSide: 480)
                guard let self else { return }
                self.isDrawingLocalFrame = false
                guard let image, self.videoID == id else { return }
                self.adoptFrame(image)
            }
            return
        }
        // The page's own frames come first; a snapshot only when they don't.
        guard Date().timeIntervalSince(lastCanvasFrameAt) > (framesFast ? 1 : 2.5) else { return }
        guard videoID != nil, isPlayingNow, !isAd, webView.window != nil, webView.alpha > 0, appIsActive else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 240
        let id = videoID
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated {
                guard let self, let image, self.videoID == id,
                      let sample = FrameSample(image), !sample.isBlank else { return }
                self.lastFrameImage = image
                self.updateColors(from: self.lastFrame ?? image)
                NotificationCenter.default.post(name: Self.frameDidChange, object: nil)
            }
        }
    }

    static let frameDidChange = Notification.Name("MusicVideoFrameDidChange")

    nonisolated private static func middle(of image: UIImage) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let rect = CGRect(x: w * 0.18, y: h * 0.2, width: w * 0.64, height: h * 0.6).integral
        return cg.cropping(to: rect).map { UIImage(cgImage: $0) } ?? image
    }

    private static func cropped(_ image: UIImage, to aspect: CGFloat) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let width = CGFloat(cg.width), height = min(CGFloat(cg.height), width / aspect)
        let rect = CGRect(x: 0, y: (CGFloat(cg.height) - height) / 2, width: width, height: height).integral
        return cg.cropping(to: rect).map { UIImage(cgImage: $0, scale: image.scale, orientation: image.imageOrientation) } ?? image
    }

    /// The song's cover, or its clip's still while the clip stands in.
    static func coverImage(for source: ArtworkSource?, points: CGFloat) -> UIImage? {
        let player = MusicVideoPlayer.shared
        if let id = player.shownSongID, player.carriedSongID == nil, source == .song(id), let still = player.thumbnail { return still }
        return source.flatMap { ArtworkImageCache.shared.imageSync(for: $0, points: points) }
    }

    /// The music video's rectangle inside a box, centered.
    static func fitted(_ rect: CGRect) -> CGRect {
        guard shared.shownSongID != nil else { return rect }
        return fittedAlways(rect)
    }

    /// Shaped like the video only when it is this cover's own clip (the
    /// previous song's may still be on while the next one starts).
    static func fitted(_ rect: CGRect, for source: ArtworkSource?) -> CGRect {
        shared.isShown(for: source) ? fittedAlways(rect) : rect
    }

    static func fittedAlways(_ rect: CGRect) -> CGRect {
        let player = MusicVideoPlayer.shared
        guard rect.width > 0, rect.height > 0 else { return rect }
        // Fit inside the box: a square cover gets the video's shape, a box
        // already shaped like the video stays as it is.
        let aspect = max(0.3, player.aspect)
        let size = rect.width / rect.height > aspect
            ? CGSize(width: rect.height * aspect, height: rect.height)
            : CGSize(width: rect.width, height: rect.width / aspect)
        return CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The video's box for a cover of this side: as wide as the cover, or
    /// for an upright clip, as tall as it (never taller than the cover).
    static func videoSize(side: CGFloat, aspect: CGFloat? = nil) -> CGSize {
        let aspect = max(0.3, aspect ?? shared.aspect)
        return aspect >= 1 ? CGSize(width: side, height: side / aspect) : CGSize(width: side * aspect, height: side)
    }

    func isShown(for source: ArtworkSource?) -> Bool {
        guard let id = shownSongID else { return false }
        return source == .song(id) || (isCarrying && carriedFromID.map { source == .song($0) } ?? false)
    }

    /// The web view's one width: the screen's (its page's device width).
    static let stageWidth: CGFloat = {
        let screen = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds.size ?? CGSize(width: 393, height: 852)
        return min(screen.width, screen.height)
    }()

    var playerAspect: CGFloat { embedAspect }

    // MARK: Black bars

    /// Where the picture lies in YouTube's player, as fractions of it.
    var stageCrop: CGRect { Self.picture(content, aspect: nativeAspect ?? embedAspect, inBoxOf: embedAspect) }

    /// The shape shown: the picture's, black bars left out.
    private var shownAspect: CGFloat {
        let crop = stageCrop
        guard crop.height > 0 else { return embedAspect }
        return embedAspect * crop.width / crop.height
    }

    /// A video of this shape fitted in a box of that one (YouTube's player,
    /// a still), then the picture within it.
    nonisolated static func picture(_ content: CGRect, aspect: CGFloat, inBoxOf box: CGFloat) -> CGRect {
        guard aspect > 0, box > 0 else { return content }
        let video = aspect > box
            ? CGRect(x: 0, y: (1 - box / aspect) / 2, width: 1, height: box / aspect)
            : CGRect(x: (1 - aspect / box) / 2, y: 0, width: aspect / box, height: 1)
        return CGRect(x: video.minX + content.minX * video.width, y: video.minY + content.minY * video.height,
                      width: content.width * video.width, height: content.height * video.height)
    }

    /// A frame or still with the black bars cut off.
    private func picture(of image: UIImage) -> UIImage {
        guard let cg = image.cgImage, cg.height > 0 else { return image }
        let box = CGFloat(cg.width) / CGFloat(cg.height)
        let crop = Self.picture(content, aspect: nativeAspect ?? box, inBoxOf: box)
        guard crop.width < 0.995 || crop.height < 0.995 else { return image }
        let rect = CGRect(x: crop.minX * CGFloat(cg.width), y: crop.minY * CGFloat(cg.height),
                          width: crop.width * CGFloat(cg.width), height: crop.height * CGFloat(cg.height)).integral
        return cg.cropping(to: rect).map { UIImage(cgImage: $0, scale: image.scale, orientation: image.imageOrientation) } ?? image
    }

    /// No frames to measure (the Mac): the video's own shape, fitted in
    /// YouTube's player, gives the bars around a vertical or square clip.
    private func applyNativeShape(_ aspect: CGFloat) {
        guard let id = videoID, MusicVideoBars.saved(for: id) == nil else { return }
        MusicVideoBars.save(BarSample.full, aspect: aspect, for: id)
        guard !content.isApproximately(BarSample.full) || nativeAspect.map({ abs($0 - aspect) > 0.01 }) ?? true else { return }
        content = BarSample.full
        nativeAspect = aspect
        let shape = shownAspect
        if !Self.looksAlike(shape, self.aspect), !isCarrying {
            boost()
            withAnimation(.spring(duration: 0.6, bounce: 0.12)) { self.aspect = shape }
        }
        carrier.setNeedsLayout()
        NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
    }

    /// The first seconds' frames tell the bars that stay (a dark scene or
    /// a title card says nothing: only bright frames count, and the
    /// picture is everything any of them lit).
    private func sampleBars(_ image: UIImage) {
        guard let id = videoID, MusicVideoBars.saved(for: id) == nil, barSamples.count < 40, !isSamplingBars else { return }
        isSamplingBars = true
        Task { [weak self] in
            let sample = await Task.detached(priority: .utility) { BarSample(image) }.value
            guard let self, self.videoID == id else { return }
            self.isSamplingBars = false
            guard let sample else { return }
            self.barSamples.append(sample)
            guard self.barSamples.count >= (self.isCarrying ? Self.quickSamples : 8) else { return }
            let found = BarSample.picture(of: self.barSamples)
            if self.barSamples.count >= 20 { MusicVideoBars.save(found, aspect: sample.aspect, for: id) }
            guard !found.isApproximately(self.content) || self.nativeAspect == nil else { return }
            self.content = found
            self.nativeAspect = sample.aspect
            let shape = self.shownAspect
            if !Self.looksAlike(shape, self.aspect), !self.isCarrying {
                vpLog("bars: picture \(found) shape \(shape)")
                self.boost()
                withAnimation(.spring(duration: 0.6, bounce: 0.12)) { self.aspect = shape }
            }
            let frame = self.lastFrameImage, still = self.thumbnailImage
            self.lastFrameImage = frame
            self.thumbnailImage = still
            self.carrier.setNeedsLayout()
            NotificationCenter.default.post(name: Self.stateDidChange, object: nil)
        }
    }

    // MARK: Page

    /// YouTube wants embeds in apps to name themselves as the referrer:
    /// https:// and the bundle ID. Without it, every video fails.
    private static let origin = URL(string: "https://\(Bundle.main.bundleIdentifier ?? "com.fares.lrc.player")")!

    private static func page(videoID: String, start: Int) -> String {
        """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body{margin:0;padding:0;background:#000;overflow:hidden;width:100%;height:100%}#p{position:absolute;left:0;top:0;width:100%;height:100%;pointer-events:none}</style>
        </head><body><div id="p"></div>
        <script>
        var player = null, ready = false, near = 0.18, far = 1.2, measuring = 0;
        function post(m) { try { window.webkit.messageHandlers.video.postMessage(m) } catch (e) {} }
        function onYouTubeIframeAPIReady() {
          player = new YT.Player('p', {
            videoId: '\(videoID)', width: '100%', height: '100%',
            playerVars: { autoplay: 0, controls: 0, disablekb: 1, fs: 0, iv_load_policy: 3, modestbranding: 1, playsinline: 1, rel: 0, mute: 1, cc_load_policy: 0, start: \(start), origin: '\(origin.absoluteString)', widget_referrer: '\(origin.absoluteString)' },
            events: {
              onReady: function () { player.mute(); ready = true; post({ type: 'ready', duration: player.getDuration() }) },
              onError: function (e) { post({ type: 'error', code: e.data }) }
            }
          });
        }
        function vp_pause() { if (ready && player) player.pauseVideo() }
        function vp_tick(t, play, canSeek, free) {
          if (!ready || !player || !player.getPlayerState) return null;
          var s = player.getPlayerState(), c = player.getCurrentTime() || 0, d = player.getDuration() || 0, seeked = 0;
          if (player.isMuted && !player.isMuted()) player.mute();
          // Full screen in iOS's player: the video leads, the song follows.
          if (free) return [c, s, 1, 0];
          if (t < 0) {
            if (s == 1 || s == 3) player.pauseVideo();
            if (canSeek && c > 0.5) { player.seekTo(0, true); seeked = 1 }
            return [c, s, 0, seeked];
          }
          if (d > 0 && t > d - 0.4) {
            if (s == 1 || s == 3) player.pauseVideo();
            return [c, s, 2, seeked];
          }
          // A seek lands late by its own loading: the next one of its kind
          // aims that far ahead. Into what's loaded (back, or just ahead) it
          // lands at once; further on, a second or more. Only seeks made
          // while playing teach it (not the first start's own wait). None
          // while loading or before the first start (the page's start, set
          // ahead by the start's wait, places it; a seek would start over).
          if (measuring && s == 1) {
            var late = t - c;
            if (Math.abs(late) < 2) {
              if (measuring == 1) near = Math.min(Math.max(near + late * 0.6, 0), 0.6);
              else far = Math.min(Math.max(far + late * 0.6, 0.3), 2.5);
            }
            measuring = 0;
          }
          if (canSeek && s != 3 && s != -1 && s != 5 && Math.abs(c - t) > 0.35) {
            var loaded = (player.getVideoLoadedFraction ? player.getVideoLoadedFraction() || 0 : 0) * d;
            var quick = t < c ? c - t < 90 : t + near < loaded - 0.5;
            // Paused, it waits right there.
            player.seekTo(t + (play ? (quick ? near : far) : 0), true); seeked = 1;
            measuring = play && (s == 1 || s == 2) ? (quick ? 1 : 2) : 0;
          }
          if (play && s != 1 && s != 3) player.playVideo();
          if (!play && (s == 1 || s == 3)) player.pauseVideo();
          return [c, s, 1, seeked];
        }
        </script>
        <script src="https://www.youtube.com/iframe_api"></script>
        </body></html>
        """
    }

    /// A merged song's page: the two parts' clips stacked, the second over
    /// the first, shown as much as `mix` says.
    private static func mergedPage(ids: [String], starts: [Int]) -> String {
        """
        <!doctype html><html><head>
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <meta name="referrer" content="strict-origin-when-cross-origin">
        <style>html,body{margin:0;padding:0;background:#000;overflow:hidden;width:100%;height:100%}.v{position:absolute;left:0;top:0;width:100%;height:100%;pointer-events:none}#q{opacity:0}</style>
        </head><body><div class="v" id="p"></div><div class="v" id="q"></div>
        <script>
        var P = [null, null], R = [false, false], N = [0.18, 0.18], F = [1.2, 1.2], M = [0, 0], posted = false, lead = 0;
        var ids = ['\(ids[0])', '\(ids[1])'], starts = [\(starts[0]), \(starts[1])];
        function post(m) { try { window.webkit.messageHandlers.video.postMessage(m) } catch (e) {} }
        function make(i) {
          P[i] = new YT.Player(i ? 'q' : 'p', {
            videoId: ids[i], width: '100%', height: '100%',
            playerVars: { autoplay: 0, controls: 0, disablekb: 1, fs: 0, iv_load_policy: 3, modestbranding: 1, playsinline: 1, rel: 0, mute: 1, cc_load_policy: 0, start: starts[i], origin: '\(origin.absoluteString)', widget_referrer: '\(origin.absoluteString)' },
            events: {
              onReady: function () {
                P[i].mute(); R[i] = true;
                if (R[0] && R[1] && !posted) { posted = true; post({ type: 'ready', duration: P[lead].getDuration() }) }
              },
              onError: function (e) { post({ type: 'error', code: e.data, part: i }) }
            }
          });
        }
        function onYouTubeIframeAPIReady() { make(0); make(1) }
        function vp_pause() { for (var i = 0; i < 2; i++) if (R[i]) P[i].pauseVideo() }
        function drive(i, t, play, canSeek) {
          var p = P[i], s = p.getPlayerState(), c = p.getCurrentTime() || 0, d = p.getDuration() || 0, seeked = 0;
          if (p.isMuted && !p.isMuted()) p.mute();
          if (t < 0) {
            if (s == 1 || s == 3) p.pauseVideo();
            if (canSeek && c > 0.5) { p.seekTo(0, true); seeked = 1 }
            return [c, s, 0, seeked];
          }
          if (d > 0 && t > d - 0.4) {
            if (s == 1 || s == 3) p.pauseVideo();
            return [c, s, 2, seeked];
          }
          // As in the single clip's page: a lead for seeks into what's
          // loaded, another for further on, taught only while playing.
          if (M[i] && s == 1) {
            var late = t - c;
            if (Math.abs(late) < 2) {
              if (M[i] == 1) N[i] = Math.min(Math.max(N[i] + late * 0.6, 0), 0.6);
              else F[i] = Math.min(Math.max(F[i] + late * 0.6, 0.3), 2.5);
            }
            M[i] = 0;
          }
          if (canSeek && s != 3 && s != -1 && s != 5 && Math.abs(c - t) > 0.35) {
            var loaded = (p.getVideoLoadedFraction ? p.getVideoLoadedFraction() || 0 : 0) * d;
            var quick = t < c ? c - t < 90 : t + N[i] < loaded - 0.5;
            p.seekTo(t + (play ? (quick ? N[i] : F[i]) : 0), true); seeked = 1;
            M[i] = play && (s == 1 || s == 2) ? (quick ? 1 : 2) : 0;
          }
          if (play && s != 1 && s != 3) p.playVideo();
          if (!play && (s == 1 || s == 3)) p.pauseVideo();
          return [c, s, 1, seeked];
        }
        function rest(i, at, canSeek) {
          var p = P[i], s = p.getPlayerState(), c = p.getCurrentTime() || 0;
          if (s == 1 || s == 3) p.pauseVideo();
          if (at >= 0 && canSeek && s != 3 && Math.abs(c - at) > 1) p.seekTo(at, true);
          return [c, s, 0, 0];
        }
        function vp_tick2(tA, tB, mix, bWakes, bRest, play, canSeek, free) {
          if (!R[0] || !R[1]) return null;
          lead = mix >= 0.5 ? 1 : 0;
          document.getElementById('q').style.opacity = mix;
          if (free) { var f = P[lead]; return [f.getCurrentTime() || 0, f.getPlayerState(), 1, 0] }
          var a = mix < 1 ? drive(0, tA, play, canSeek) : rest(0, -1, false);
          var b = mix > 0 || bWakes ? drive(1, tB, play, canSeek) : rest(1, bRest, canSeek);
          return lead ? b : a;
        }
        </script>
        <script src="https://www.youtube.com/iframe_api"></script>
        </body></html>
        """
    }

    /// In YouTube's frame: only the video (none of its buttons, icons,
    /// titles or overlays), and word of ads (the cover stays meanwhile).
    private static let frameScript = """
    (function () {
      if (location.hostname.indexOf('youtube') < 0) return;
      // Nothing but the picture: every element hidden, the video shown
      // again (a visible child shows inside a hidden parent).
      var css = 'body *{visibility:hidden!important;pointer-events:none!important}video{visibility:visible!important}' +
        '.html5-video-player>*:not(.html5-video-container){display:none!important}' +
        '.ytp-bezel,.ytp-bezel-text-wrapper,.ytp-pause-overlay,.ytp-large-play-button,.ytp-spinner,.ytp-chrome-top,.ytp-chrome-bottom,.ytp-gradient-top,.ytp-gradient-bottom,.ytp-watermark,.ytp-cued-thumbnail-overlay{display:none!important;opacity:0!important}' +
        'html,body,.html5-video-player{background:#000!important}video{object-fit:contain!important}';
      function addStyle() {
        if (document.getElementById('vp-style')) return;
        var style = document.createElement('style');
        style.id = 'vp-style';
        style.textContent = css;
        (document.head || document.documentElement).appendChild(style);
      }
      addStyle();
      new MutationObserver(addStyle).observe(document.documentElement, { childList: true, subtree: true });
      // As fast as the app asks (a mashup's voice sped up or slowed), kept
      // when the player sets its own rate again.
      var rate = 1;
      function keepRate(v) { if (v && v.tagName === 'VIDEO' && Math.abs(v.playbackRate - rate) > 0.001) v.playbackRate = rate }
      window.vp_rate = function (r) { rate = r; keepRate(document.querySelector('video')) };
      document.addEventListener('ratechange', function (e) { keepRate(e.target) }, true);
      document.addEventListener('playing', function (e) { keepRate(e.target) }, true);
      // Muted for good: the song's own sound is heard, never the clip's.
      document.addEventListener('volumechange', function (e) {
        var v = e.target;
        if (v && v.tagName === 'VIDEO' && !v.muted) v.muted = true;
      }, true);
      var lastAd = null, toldSignIn = false;
      setInterval(function () {
        var p = document.querySelector('.html5-video-player');
        var ad = !!(p && (p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting')));
        if (ad !== lastAd) {
          lastAd = ad;
          try { window.webkit.messageHandlers.video.postMessage({ type: 'ad', ad: ad }) } catch (e) {}
        }
        // "Sign in to confirm you're not a bot": YouTube holding back every
        // video on this connection, not this one's owner (its screen, in
        // any language, links to Google's sign-in).
        if (!toldSignIn && document.querySelector('a[href^="https://accounts.google.com/ServiceLogin"]')) {
          toldSignIn = true;
          try { window.webkit.messageHandlers.video.postMessage({ type: 'signIn' }) } catch (e) {}
        }
      }, 400);
      // The frame on screen, drawn from the video itself (WebKit's
      // snapshots leave a playing video out): it stands in for the video
      // while that moves.
      // Every 0.35 s while things move (or black bars are being looked
      // for); every 1.5 s at rest, the app asking for one at once when a
      // touch may start a move.
      var canvas = null, fast = true, timer = null, sentSize = null;
      function capture() {
        var v = document.querySelector('video');
        if (document.hidden || !v || v.paused || v.readyState < 2 || !v.videoWidth || lastAd) return;
        try {
          canvas = canvas || document.createElement('canvas');
          var w = 480, h = Math.round(w * v.videoHeight / v.videoWidth);
          if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h }
          canvas.getContext('2d').drawImage(v, 0, 0, w, h);
          window.webkit.messageHandlers.video.postMessage({ type: 'frame', data: canvas.toDataURL('image/jpeg', 0.75) });
        } catch (e) {
          // On the Mac the frame can't be read back (cross-origin): the
          // video's own shape at least tells a vertical clip's bars.
          var size = v.videoWidth + 'x' + v.videoHeight;
          if (size !== sentSize) {
            sentSize = size;
            window.webkit.messageHandlers.video.postMessage({ type: 'size', width: v.videoWidth, height: v.videoHeight });
          }
        }
      }
      function schedule() {
        clearTimeout(timer);
        timer = setTimeout(function () { capture(); schedule() }, fast ? 350 : 1500);
      }
      window.vp_frames = function (f, now) { fast = f; if (now) capture(); schedule() };
      schedule();
      // Its floating window, asked by the app; its play and pause told back.
      window.vp_pip = function () {
        var v = document.querySelector('video');
        if (!v || !v.webkitSupportsPresentationMode || !v.webkitSupportsPresentationMode('picture-in-picture')) return;
        v.webkitSetPresentationMode('picture-in-picture');
      };
      function inPip(v) { return v && v.webkitPresentationMode === 'picture-in-picture' }
      document.addEventListener('webkitpresentationmodechanged', function (e) {
        try { window.webkit.messageHandlers.video.postMessage({ type: 'pip', on: inPip(e.target) }) } catch (err) {}
      }, true);
      ['play', 'pause'].forEach(function (name) {
        document.addEventListener(name, function (e) {
          if (!inPip(e.target)) return;
          try { window.webkit.messageHandlers.video.postMessage({ type: 'pipPlay', playing: name === 'play' }) } catch (err) {}
        }, true);
      });
    })();
    """
}

/// How far black bars reach into a bright frame, from each side.
struct BarSample: Sendable {
    let top: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat
    /// The frame's width over height (the video's own).
    let aspect: CGFloat

    init?(_ image: UIImage) {
        guard let cg = image.cgImage, cg.width > 16, cg.height > 16 else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        // Lit pixels per row and column (a logo in a bar stays a few).
        var rows = [Int](repeating: 0, count: height), columns = [Int](repeating: 0, count: width)
        var total = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                total += r + g + b
                if max(r, g, b) > 30 { rows[y] += 1; columns[x] += 1 }
            }
        }
        // A dark frame can't tell a bar from the night.
        guard Double(total) / Double(width * height * 3) >= 26 else { return nil }
        let rowLit = max(2, width / 40), columnLit = max(2, height / 40)
        guard let first = rows.firstIndex(where: { $0 > rowLit }), let last = rows.lastIndex(where: { $0 > rowLit }),
              let leading = columns.firstIndex(where: { $0 > columnLit }), let trailing = columns.lastIndex(where: { $0 > columnLit }) else { return nil }
        top = CGFloat(first) / CGFloat(height)
        bottom = CGFloat(height - 1 - last) / CGFloat(height)
        left = CGFloat(leading) / CGFloat(width)
        right = CGFloat(width - 1 - trailing) / CGFloat(width)
        aspect = CGFloat(width) / CGFloat(height)
    }

    /// The picture all the frames lit: bars come in even pairs and most of
    /// the frame stays. Thin bars count too (a few pixels on a 720 px
    /// snapshot), and the cut goes a hair past the bar: its edge is soft
    /// from compression and would otherwise stay as a fine line.
    /// Always a hair cut on every side: a bar of a pixel or two (too thin
    /// to find) or the player's own rounding never shows as a black line.
    static let edge: CGFloat = 0.006

    /// The whole frame, with that hair cut.
    static let full = CGRect(x: edge, y: edge, width: 1 - 2 * edge, height: 1 - 2 * edge)

    static func picture(of samples: [BarSample]) -> CGRect {
        func pair(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let bar = min(a, b)
            return abs(a - b) <= 0.03 && bar >= 0.005 ? bar + 0.006 : edge
        }
        var vertical = pair(samples.map(\.top).min() ?? 0, samples.map(\.bottom).min() ?? 0)
        var horizontal = pair(samples.map(\.left).min() ?? 0, samples.map(\.right).min() ?? 0)
        if 1 - 2 * vertical < 0.4 { vertical = edge }
        if 1 - 2 * horizontal < 0.4 { horizontal = edge }
        return CGRect(x: horizontal, y: vertical, width: 1 - 2 * horizontal, height: 1 - 2 * vertical)
    }
}

/// The black bars found in each video, so the next time it starts cut.
@MainActor
enum MusicVideoBars {
    // v2: thin bars and the edge margin; videos measured before sample again.
    private static let key = "musicVideoBars3"
    private static var cache: [String: [Double]] = UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]] ?? [:]

    static func saved(for id: String) -> (content: CGRect, aspect: CGFloat)? {
        guard let v = cache[id], v.count == 5 else { return nil }
        return (CGRect(x: v[0], y: v[1], width: v[2], height: v[3]), CGFloat(v[4]))
    }

    static func save(_ content: CGRect, aspect: CGFloat, for id: String) {
        cache[id] = [content.minX, content.minY, content.width, content.height, aspect].map(Double.init)
        UserDefaults.standard.set(cache, forKey: key)
    }
}

/// What a frame looks like at a glance: blank (black, or not drawn) and
/// how much of its height isn't a black bar.
private struct FrameSample {
    let isBlank: Bool
    let contentFraction: CGFloat?

    init?(_ image: UIImage) {
        guard let cg = image.cgImage, cg.width > 4, cg.height > 4 else { return nil }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        // Each row's brightest pixel.
        var rows = [Int](repeating: 0, count: height)
        for y in 0..<height {
            var brightest = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                brightest = max(brightest, Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
            }
            rows[y] = brightest
        }
        let dark = 22
        var total = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            total += Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2])
        }
        let mean = Double(total) / Double(width * height * 3)
        isBlank = (rows.max() ?? 0) < 30 || mean < 16
        guard !isBlank else { contentFraction = nil; return }
        let top = rows.firstIndex { $0 > dark } ?? 0
        let bottom = height - 1 - (rows.lastIndex { $0 > dark } ?? (height - 1))
        // Bars come in pairs; a dark scene at the top alone isn't one.
        if top > 0 || bottom > 0, abs(top - bottom) <= max(2, height / 20) {
            contentFraction = CGFloat(height - top - bottom) / CGFloat(height)
        } else {
            contentFraction = 1
        }
    }
}

/// Where the video shows: YouTube's player, centered, cut to the frame
/// (so black bars fall outside).
/// Sideways, the cover's half of the screen: the pages swiping there are
/// cut to it, from the screen's edge to the lyrics' (where they fade).
/// The video, drawn over everything, is cut the same way.
struct MusicVideoClip: Equatable {
    /// The region's width, and how far its middle lies from the clipping
    /// view's.
    var width: CGFloat
    var shift: CGFloat
    /// How far it fades out at its edge by the lyrics, and which edge.
    var fade: CGFloat
    var fadesMaxX: Bool
}

/// A view around a place whose pages are cut to a region.
@MainActor
protocol MusicVideoClipping: UIView {
    var videoClip: MusicVideoClip? { get }
}

final class MusicVideoHostView: UIView {
    enum Role { case large, compact, mini, flight, fullScreen }

    /// Full screen: the video lies under this view of the same container
    /// (its controls), not over everything.
    weak var carrierBelow: UIView?

    /// The video goes inside this view, not over the page: a context
    /// menu's preview is drawn off screen and shown mirrored, the mirror
    /// showing only what's inside it.
    var carriesInside = false

    let role: Role
    private let stillView = UIImageView()
    /// The video lies over this place right now: its still shows under it
    /// (until the video's first frame plays).
    var holds = false {
        didSet { if oldValue != holds { updateHolding() } }
    }

    init(role: Role) {
        self.role = role
        super.init(frame: .zero)
        clipsToBounds = true
        layer.cornerCurve = .continuous
        backgroundColor = .clear
        isUserInteractionEnabled = false
        stillView.isHidden = true
        stillView.contentMode = .scaleAspectFill
        stillView.clipsToBounds = true
        addSubview(stillView)
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: MusicVideoPlayer.stateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: MusicVideoPlayer.frameDidChange, object: nil)
        update()
        updateHolding()
    }

    override init(frame: CGRect) { fatalError("init(role:)") }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The still is only seen while holding: no image swaps otherwise.
    @objc private func update() {
        guard holds else { return }
        let player = MusicVideoPlayer.shared
        let isBare = player.carriedSongID != nil && player.carryStill == nil
        if stillView.isHidden != isBare {
            stillView.isHidden = isBare
            backgroundColor = isBare ? .clear : .black
        }
        guard !isBare else { return }
        let still = player.carryStill ?? player.still
        if stillView.image !== still { stillView.image = still }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        // Out before this view leaves: the video never leaves its window
        // (it would go blank a moment).
        if newWindow == nil, carriesInside { MusicVideoPlayer.shared.detach(self) }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            // Made for the song just swiped to: its card from the first
            // frame, before the video is over it.
            if role == .large || role == .compact, MusicVideoPlayer.shared.carryStill != nil { holds = true }
            MusicVideoPlayer.shared.attach(self)
        } else {
            MusicVideoPlayer.shared.detach(self)
        }
    }

    private func updateHolding() {
        stillView.isHidden = !holds
        backgroundColor = holds ? .black : .clear
        update()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // The video's rectangle, fitted in the place, centered.
        stillView.frame = MusicVideoPlayer.fittedAlways(bounds)
    }
}

/// The video itself, over its place: YouTube's player at its one size
/// (the screen's width: its page lays out at device width, no zoom),
/// scaled to the place's width, centered; and the last frame over it
/// while it draws again after a move.
final class MusicVideoCarrier: UIView {
    /// Rounds and cuts the video; the carrier itself casts the cover's
    /// shadow around it.
    private let clip = UIView()
    private let stage = UIView()
    private let coverView = UIImageView()
    private(set) var covers = false

    var cornerRadius: CGFloat {
        get { clip.layer.cornerRadius }
        set {
            guard clip.layer.cornerRadius != newValue else { return }
            clip.layer.cornerRadius = newValue
            updateShadowPath()
        }
    }

    /// Empty until a video is asked for (see `replace(webView:)`).
    init(webView: WKWebView?) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.shadowColor = UIColor.black.cgColor
        clip.isUserInteractionEnabled = false
        clip.clipsToBounds = true
        clip.layer.cornerCurve = .continuous
        addSubview(clip)
        stage.isUserInteractionEnabled = false
        if let webView { replace(webView: webView) }
        clip.addSubview(stage)
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.isHidden = true
        clip.addSubview(coverView)
    }

    /// The cover's shadow for a place this wide (a flight's grows and
    /// shrinks between the two).
    func setShadow(width: CGFloat, role: MusicVideoHostView.Role) {
        let (opacity, radius, y): (CGFloat, CGFloat, CGFloat)
        let isMini = role == .mini
        if role == .fullScreen {
            (opacity, radius, y) = (0, 0, 0)
        } else if role == .large {
            // The cover page casts it: it swipes, grows and lands with it,
            // whether or not the video is over it yet.
            (opacity, radius, y) = (0, 28, 18)
        } else if isMini || width < 56 {
            let t = isMini ? 0 : min(1, max(0, (width - 40) / 16))
            (opacity, radius, y) = (0.18 + t * 0.08, 3 + t * 9, 1 + t * 6)
        } else {
            let t = min(1, max(0, (width - 56) / 244))
            (opacity, radius, y) = (0.26 + t * 0.06, 12 + t * 16, 7 + t * 11)
        }
        if abs(CGFloat(layer.shadowOpacity) - opacity) > 0.002 { layer.shadowOpacity = Float(opacity) }
        if abs(layer.shadowRadius - radius) > 0.05 { layer.shadowRadius = radius }
        if abs(layer.shadowOffset.height - y) > 0.05 { layer.shadowOffset = CGSize(width: 0, height: y) }
    }

    /// Where it's going at once: nothing left of its animations.
    func stopMoving() {
        for layer in [layer, clip.layer, stage.layer] { layer.removeAllAnimations() }
    }

    private func updateShadowPath() {
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: clip.layer.cornerRadius).cgPath
    }

    /// The region the video may show in, in this view's space (see
    /// `MusicVideoClip`): the pages around its place are cut the same way.
    struct Region: Equatable {
        var rect: CGRect
        var fade: CGFloat
        var fadesMaxX: Bool
    }

    private(set) var region: Region?
    private lazy var regionMask: CAGradientLayer = {
        let mask = CAGradientLayer()
        mask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        return mask
    }()

    /// Masks the video (its shadow too) to `region`, or no more.
    func setRegion(_ region: Region?) {
        guard region != self.region else { return }
        self.region = region
        guard let region else {
            layer.mask = nil
            return
        }
        let mask = regionMask
        mask.frame = region.rect
        let fade = min(0.5, region.fade / max(1, region.rect.width))
        mask.startPoint = CGPoint(x: region.fadesMaxX ? 0 : 1, y: 0.5)
        mask.endPoint = CGPoint(x: region.fadesMaxX ? 1 : 0, y: 0.5)
        mask.locations = [0, NSNumber(value: Double(1 - fade)), 1]
        if layer.mask !== mask { layer.mask = mask }
    }

    override init(frame: CGRect) { fatalError("init(webView:)") }

    func replace(webView: WKWebView) {
        // Not laid out yet: the stage takes the page's size (it is born at
        // its one size).
        if stage.bounds.isEmpty { stage.frame = webView.bounds }
        webView.frame = stage.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stage.addSubview(webView)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func cover(with image: UIImage?) {
        guard let image else { return }
        covers = true
        coverView.layer.removeAllAnimations()
        coverView.image = image
        coverView.alpha = 1
        coverView.isHidden = false
    }

    // MARK: The next song's card

    private let cardModel = MusicVideoCarryModel()
    private var card: (UIView & UIContentView)?
    private var cardSize = CGSize.zero
    private var cardStill: UIImageView?
    private var cardID = 0

    /// The next song's cover and title over the video, filling its frame.
    /// `still`: the card as it will be drawn, over it until it is.
    func showCard(for song: Song, aspect: CGFloat, animated: Bool, still: UIImage? = nil) {
        cardID += 1
        cardSize = MusicVideoCarryCard.canvas(aspect: aspect)
        if card == nil {
            let model = cardModel
            let view = UIHostingConfiguration { MusicVideoCarryCard(model: model) }
                .margins(.all, 0)
                .makeContentView()
            view.backgroundColor = .black
            view.isUserInteractionEnabled = false
            view.alpha = 0
            clip.addSubview(view)
            card = view
        }
        guard let card else { return }
        cardModel.size = cardSize
        let seen = card.alpha > 0.01
        card.layer.removeAllAnimations()
        withAnimation(animated && seen ? .spring(duration: 0.6, bounce: 0.12) : nil) { cardModel.song = song }
        card.bounds = CGRect(origin: .zero, size: cardSize)
        cardStill?.removeFromSuperview()
        cardStill = nil
        if let still {
            let view = UIImageView(image: still)
            view.frame = card.bounds
            card.addSubview(view)
            cardStill = view
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                view.removeFromSuperview()
                if self?.cardStill === view { self?.cardStill = nil }
            }
        }
        setNeedsLayout()
        layoutCard()
        if animated {
            UIView.animate(withDuration: 0.5, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) { card.alpha = 1 }
        } else {
            card.alpha = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.card === card else { return }
            withAnimation(.smooth) { self.cardModel.showsProgress = true }
        }
    }

    func hideCard(after delay: TimeInterval) {
        guard let card else { return }
        cardID += 1
        let id = cardID
        UIView.animate(withDuration: delay > 0 ? 0.01 : 0.5, delay: delay, options: [.curveEaseInOut, .beginFromCurrentState]) {
            card.alpha = 0
        } completion: { [weak self] _ in
            guard let self, self.cardID == id else { return }
            card.removeFromSuperview()
            self.card = nil
            self.cardModel.song = nil
            self.cardModel.showsProgress = false
        }
    }

    /// The last frame out from under a card (which still hides it).
    func uncover(at delay: TimeInterval) {
        guard covers else { return }
        guard delay > 0 else {
            covers = false
            coverView.isHidden = true
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.uncover(at: 0) }
    }

    private func layoutCard() {
        guard let card, cardSize.width > 0, bounds.width > 0 else { return }
        // Drawn once, then only scaled, as the video is.
        let scale = max(bounds.width / cardSize.width, bounds.height / cardSize.height)
        card.center = CGPoint(x: bounds.midX, y: bounds.midY)
        card.transform = CGAffineTransform(scaleX: scale, y: scale)
        let small = max(bounds.width, bounds.height) < 60
        if cardModel.isSmall != small { withAnimation(.smooth(duration: 0.25)) { cardModel.isSmall = small } }
    }

    func uncover() {
        guard covers else { return }
        covers = false
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) {
            self.coverView.alpha = 0
        } completion: { _ in
            guard !self.covers else { return }
            self.coverView.isHidden = true
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        clip.frame = bounds
        coverView.frame = bounds
        updateShadowPath()
        layoutCard()
        guard bounds.width > 0 else { return }
        let width = MusicVideoPlayer.stageWidth
        let size = CGSize(width: width, height: width / max(0.5, MusicVideoPlayer.shared.playerAspect))
        if stage.bounds.size != size {
            stage.transform = .identity
            stage.bounds = CGRect(origin: .zero, size: size)
            stage.layoutIfNeeded()
        }
        // The picture (black bars left out) fills the place.
        let crop = MusicVideoPlayer.shared.stageCrop
        let picture = CGSize(width: max(1, size.width * crop.width), height: max(1, size.height * crop.height))
        let scale = max(bounds.width / picture.width, bounds.height / picture.height)
        stage.center = CGPoint(x: bounds.midX - (crop.midX - 0.5) * size.width * scale,
                               y: bounds.midY - (crop.midY - 0.5) * size.height * scale)
        stage.transform = CGAffineTransform(scaleX: scale, y: scale)
    }
}

private extension CGRect {
    func isApproximately(_ other: CGRect) -> Bool {
        abs(minX - other.minX) < 0.01 && abs(minY - other.minY) < 0.01
            && abs(width - other.width) < 0.01 && abs(height - other.height) < 0.01
    }
}

struct MusicVideoHost: UIViewRepresentable {
    var role: MusicVideoHostView.Role = .large
    var cornerRadius: CGFloat = 0
    /// The video inside the place (a context menu's preview).
    var carriesInside = false

    func makeUIView(context: Context) -> MusicVideoHostView {
        let view = MusicVideoHostView(role: role)
        view.carriesInside = carriesInside
        return view
    }
    func updateUIView(_ view: MusicVideoHostView, context: Context) {
        view.layer.cornerRadius = cornerRadius
        view.setNeedsLayout()
    }
}

/// When the video found isn't the right one: YouTube's other results (or
/// a search of one's own) to pick from, and the video's timing.
struct MusicVideoPickerSheet: View {
    /// The song playing; a merged one has a tab for each part's clip.
    private let playing: Song

    init(song: Song) { playing = song }

    @Environment(\.dismiss) private var dismiss
    @State private var partIndex = 0
    private var parts: [Song] {
        let parts = MusicVideoPlayer.shared.videoSongs(for: playing)
        return parts.isEmpty ? [playing] : parts
    }
    /// The part being picked for (the song itself when not merged).
    private var song: Song { parts[min(partIndex, parts.count - 1)] }
    @ObservedObject private var player = MusicVideoPlayer.shared
    @State private var candidates: [MusicVideoCandidate] = []
    @State private var query = ""
    @State private var isSearching = false
    @State private var error: String?
    /// The intro's length (or the outro's).
    @State private var offset: TimeInterval = 0
    @State private var hasOutro = false
    @State private var showsChannels = false
    /// Showing a search typed by hand: everything it found is listed.
    @State private var isCustomSearch = false

    private var choice: MusicVideoChoice { MusicVideoStore.choice(for: song.id) }

    /// Channels with this very song in the results, not yet the artist's:
    /// most likely theirs under another name.
    private var channelSuggestions: [String] {
        let artist = MusicVideoChannels.artist(of: song)
        let artistKey = MusicVideoChannels.compact(artist)
        let known = Set(MusicVideoChannels.names(for: artist).map(MusicVideoChannels.compact))
        let songWords = YouTubeSearch.words(YouTubeSearch.normalized(YouTubeSearch.cleanTitle(song.title)))
        var seen = Set<String>()
        return candidates.compactMap { candidate in
            let key = MusicVideoChannels.compact(candidate.channel)
            let titleWords = Set(YouTubeSearch.words(YouTubeSearch.normalized(candidate.title)))
            guard key.count >= 3, !candidate.channel.hasSuffix(" - Topic"), !songWords.isEmpty,
                  songWords.allSatisfy(titleWords.contains), artistKey.isEmpty || !key.contains(artistKey),
                  !known.contains(key), seen.insert(key).inserted else { return nil }
            return candidate.channel
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if parts.count > 1 {
                    Section {
                        Picker("Part", selection: $partIndex.animation(.smooth)) {
                            ForEach(parts.indices, id: \.self) { index in
                                Text(parts[index].title).tag(index)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    } footer: {
                        Text("A merged song: each part plays its own video, with the merge's transition.")
                    }
                }
                if choice.videoID != nil {
                    Section {
                        Picker("Extra in the Clip", selection: Binding(get: { hasOutro }, set: setHasOutro)) {
                            Text("Intro").tag(false)
                            Text("Outro").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(hasOutro ? "Outro Length" : "Intro Length")
                                    .contentTransition(.interpolate)
                                Spacer()
                                Text(offsetText)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .contentTransition(.numericText())
                            }
                            HStack(spacing: 12) {
                                Button("Earlier", systemImage: "minus") { nudge(-0.5) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.glass)
                                Slider(value: $offset, in: hasOutro ? 0...240 : -60...180, step: 0.1) { editing in
                                    if !editing { player.setPartLength(offset, for: song) }
                                }
                                Button("Later", systemImage: "plus") { nudge(0.5) }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.glass)
                            }
                        }
                        if choice.offset == nil, let source = player.detectedSource(for: song) {
                            Label(source.explanation, systemImage: "wand.and.sparkles")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if choice.offset != nil {
                            Button("Reset") {
                                player.setOffset(nil, for: song)
                                withAnimation(.smooth) { offset = player.partLength(for: song) }
                            }
                        }
                    } footer: {
                        Text(hasOutro
                             ? "The clip goes on after the song (an ending scene): set how long, and the picture starts with the song."
                             : "The clip starts before the song (an opening scene): set how long. Also shifts a picture that runs ahead of or behind the song.")
                    }
                }
                Section {
                    if isSearching && candidates.isEmpty {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                        .listRowBackground(Color.clear)
                    }
                    ForEach(shownCandidates) { candidate in
                        Button { pick(candidate) } label: { row(candidate) }
                            .buttonStyle(.plain)
                    }
                } header: {
                    if !shownCandidates.isEmpty { Text("Videos on YouTube") }
                } footer: {
                    if let error {
                        Text(error).foregroundStyle(.red)
                    } else if !isSearching && shownCandidates.isEmpty {
                        Text("No videos found. Search for it above.")
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search YouTube")
            .onSubmit(of: .search) { search(query) }
            .navigationTitle("Music Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { showsChannels = true } label: {
                            Label("YouTube Channels…", systemImage: "person.crop.rectangle.stack")
                            Text(MusicVideoChannels.artist(of: song))
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .navigationDestination(isPresented: $showsChannels) {
                MusicVideoChannelsView(artist: MusicVideoChannels.artist(of: song), suggestions: channelSuggestions) {
                    channelsChanged()
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear(perform: loadPart)
        .onChange(of: partIndex) { loadPart() }
        // A video found blocked while the sheet is open gets its mark.
        .onChange(of: player.revision) {
            if let saved = choice.candidates, !saved.isEmpty { candidates = rescored(saved) }
        }
    }

    /// The song's own search lists only videos with its title or by its
    /// artist (and the one chosen); a typed search lists all it found.
    private var shownCandidates: [MusicVideoCandidate] {
        guard !isCustomSearch else { return candidates }
        return candidates.filter { $0.id == choice.videoID || LocalMusicVideo.isLocal($0.id) || YouTubeSearch.isRelevant($0, for: song) }
    }

    /// Saved scores were given by an older version of the search.
    private func rescored(_ saved: [MusicVideoCandidate]) -> [MusicVideoCandidate] {
        var scored: [(index: Int, candidate: MusicVideoCandidate)] = []
        for (index, candidate) in saved.enumerated() {
            var candidate = candidate
            if candidate.score > -100, !LocalMusicVideo.isLocal(candidate.id) { candidate.score = YouTubeSearch.score(candidate, for: song) }
            scored.append((index, candidate))
        }
        scored.sort { first, second in
            first.candidate.score != second.candidate.score ? first.candidate.score > second.candidate.score : first.index < second.index
        }
        return scored.map(\.candidate)
    }

    private func loadPart() {
        query = YouTubeSearch.query(for: song)
        isCustomSearch = false
        candidates = rescored(choice.candidates ?? [])
        hasOutro = player.hasOutro(for: song)
        offset = player.partLength(for: song)
        error = nil
        if candidates.isEmpty { search(nil) }
    }

    private var offsetText: String {
        if hasOutro || offset == 0 { return String(format: "%.1f s", abs(offset)) }
        return String(format: "%@%.1f s", offset > 0 ? "+" : "−", abs(offset))
    }

    private func nudge(_ step: TimeInterval) {
        let range: ClosedRange<TimeInterval> = hasOutro ? 0...240 : -60...180
        withAnimation(.smooth) { offset = min(range.upperBound, max(range.lowerBound, ((offset + step) * 10).rounded() / 10)) }
        player.setPartLength(offset, for: song)
    }

    private func setHasOutro(_ value: Bool) {
        withAnimation(.smooth) { hasOutro = value }
        player.setHasOutro(value, for: song)
        withAnimation(.smooth) { offset = player.partLength(for: song) }
    }

    private func row(_ candidate: MusicVideoCandidate) -> some View {
        HStack(spacing: 12) {
            AsyncImage(url: candidate.thumbnail) { image in
                image.resizable().aspectRatio(16 / 9, contentMode: .fill)
            } placeholder: {
                Rectangle().fill(.quaternary)
            }
            .frame(width: 112, height: 63)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(alignment: .bottomTrailing) {
                Text(YouTubeSearch.durationText(candidate.duration))
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .padding(4)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.title)
                    .font(.subheadline)
                    .lineLimit(2)
                if candidate.isBlocked == true {
                    Label("Only Plays on YouTube", systemImage: "nosign")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(LocalMusicVideo.isLocal(candidate.id) ? String(localized: "Imported Video") : candidate.channel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if candidate.id == choice.videoID {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tint)
            }
        }
        .opacity(candidate.isBlocked == true ? 0.55 : 1)
        .contentShape(Rectangle())
        // New identity only when the row's own marks change: an offset nudge
        // keeps the thumbnails instead of reloading all of them.
        .id("\(candidate.id)-\(candidate.isBlocked == true)-\(candidate.id == choice.videoID)")
    }

    private func pick(_ candidate: MusicVideoCandidate) {
        player.choose(candidate, for: song, byHand: true)
        withAnimation(.smooth) {
            hasOutro = player.hasOutro(for: song)
            offset = player.partLength(for: song)
        }
    }

    /// The artist's channels changed: their songs left without a clip are
    /// looked up again, this one now.
    private func channelsChanged() {
        let artist = MusicVideoChannels.artist(of: song)
        MusicVideoStore.forgetMisses(of: AppModel.shared.libraryService.songs.filter { MusicVideoChannels.artist(of: $0) == artist })
        search(nil, choosesIfNone: true)
    }

    private func search(_ text: String?, choosesIfNone: Bool = false) {
        let typed = text?.trimmingCharacters(in: .whitespaces)
        // The song's own query is the automatic search (which also looks
        // on the artist's other channels).
        let custom = typed?.isEmpty == false && typed != YouTubeSearch.query(for: song) ? typed : nil
        isSearching = true
        error = nil
        let target = song
        Task {
            do {
                let found = try await player.search(custom, for: target)
                if target.id == song.id {
                    withAnimation(.smooth) {
                        isCustomSearch = custom != nil
                        candidates = found
                    }
                }
                if choosesIfNone, MusicVideoStore.choice(for: target.id).videoID == nil,
                   let best = found.first(where: { $0.isBlocked != true }), best.score >= YouTubeSearch.acceptedScore {
                    player.choose(best, for: target)
                    if target.id == song.id {
                        withAnimation(.smooth) {
                            hasOutro = player.hasOutro(for: target)
                            offset = player.partLength(for: target)
                        }
                    }
                }
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            isSearching = false
        }
    }
}

/// Wrong Video/Timing? › ··· › the artist's channels: the YouTube channels
/// their videos are on under another name.
struct MusicVideoChannelsView: View {
    let artist: String
    /// Channels in the results that may be the artist's.
    let suggestions: [String]
    let changed: () -> Void

    @State private var names: [String] = []
    @State private var newName = ""
    @State private var isEdited = false

    private var shownSuggestions: [String] {
        let known = Set(names.map(MusicVideoChannels.compact))
        return suggestions.filter { !known.contains(MusicVideoChannels.compact($0)) }
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "person.crop.rectangle.stack.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.white)
                        .padding(.bottom, 4)
                    Text("Find More Videos by \(artist)")
                        .font(.title3.weight(.bold))
                    Text("Some of their videos may be on channels with another name: an old channel, a side project, a label. Add those names: their videos then count as \(artist)’s, and VibePod also searches with them when it finds nothing.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
            }
            Section {
                ForEach(names, id: \.self) { name in
                    Text(name)
                }
                .onDelete { offsets in
                    withAnimation(.smooth) { names.remove(atOffsets: offsets) }
                    save()
                }
                HStack {
                    TextField("Channel Name", text: $newName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { add(newName) }
                    if MusicVideoChannels.compact(newName).count >= 3 {
                        Button("Add", systemImage: "plus.circle.fill") { add(newName) }
                            .labelStyle(.iconOnly)
                            .symbolRenderingMode(.multicolor)
                            .font(.title3)
                            .buttonStyle(.borderless)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.smooth, value: MusicVideoChannels.compact(newName).count >= 3)
            } footer: {
                Text("A word from the channel’s name or from the videos’ titles is enough: it doesn’t have to be the exact channel name.")
            }
            if !shownSuggestions.isEmpty {
                Section {
                    ForEach(shownSuggestions, id: \.self) { name in
                        Button { add(name) } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "plus.circle.fill")
                                    .symbolRenderingMode(.multicolor)
                                    .font(.title3)
                                Text(name)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .tint(.primary)
                    }
                } header: {
                    Text("In the Results")
                } footer: {
                    Text("Channels with this song among the videos found.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("YouTube Channels")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { names = MusicVideoChannels.names(for: artist) }
        .onDisappear { if isEdited { changed() } }
    }

    private func add(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        newName = ""
        let key = MusicVideoChannels.compact(name)
        guard key.count >= 3, !names.contains(where: { MusicVideoChannels.compact($0) == key }) else { return }
        withAnimation(.smooth) { names.append(name) }
        save()
    }

    private func save() {
        MusicVideoChannels.setNames(names, for: artist)
        isEdited = true
    }
}

/// Extras › Music Videos: the switch and the YouTube key.
struct MusicVideoCard: View {
    @AppStorage(MusicVideoFeature.enabledKey) private var isEnabled = true
    @AppStorage(MusicVideoAutoMode.key) private var autoMode = MusicVideoAutoMode.off.rawValue
    @AppStorage(MusicVideoFeature.carriesKey) private var carriesOn = true
    @State private var open = false

    private var autoModeFootnote: LocalizedStringKey {
        switch MusicVideoAutoMode(rawValue: autoMode) ?? .off {
        case .off: "Every song starts with its cover. Tap it to show the video."
        case .associated: "Songs whose video you already watched show it right away."
        case .always: "Opening Now Playing looks up the video of every song."
        }
    }
    @State private var key = MusicVideoFeature.apiKey ?? ""
    @State private var backupKey = MusicVideoFeature.backupAPIKey ?? ""

    var body: some View {
        CollapsibleGlassCard(title: "YouTube Videos", systemImage: "play.tv.fill", expanded: $open) {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Music Video Instead of Cover", isOn: $isEnabled.animation(.smooth))
                    .onChange(of: isEnabled) { notify() }
                Text("Tap the cover in Now Playing: the song's YouTube music video takes its place, muted and in time with your file. Tap it again for the cover.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if isEnabled {
                    Picker("Show Video", selection: $autoMode) {
                        Text("Tap to Show").tag(MusicVideoAutoMode.off.rawValue)
                        Text("Previously Played Videos").tag(MusicVideoAutoMode.associated.rawValue)
                        Text("Automatically").tag(MusicVideoAutoMode.always.rawValue)
                    }
                    .pickerStyle(.menu)
                    .onChange(of: autoMode) { notify() }
                    Text(autoModeFootnote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Toggle("Continue with the Next Video", isOn: $carriesOn)
                    Text("When the song changes while its video is on, the next one's loads in the same frame instead of going back to the cover.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    SecureField("YouTube API Key", text: $key)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .onSubmit(save)
                        .onChange(of: key) { save() }
                    Text("Optional: without a key, videos are found with YouTube’s own search. A key uses the official API instead (free in Google Cloud Console, with YouTube Data API v3 turned on: about 100 songs a day, each looked up once); past that, YouTube’s search takes over.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    SecureField("Backup API Key", text: $backupKey)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .onSubmit(saveBackup)
                        .onChange(of: backupKey) { saveBackup() }
                    Text("Optional: a key from another Google Cloud project, used once the first one runs out of searches for the day.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Link(destination: URL(string: "https://console.cloud.google.com/apis/library/youtube.googleapis.com")!) {
                        Label("Open Google Cloud Console", systemImage: "arrow.up.right.square")
                            .font(.footnote.weight(.medium))
                    }
                }
            }
        }
        .featureTint(FeatureTint.musicVideo)
    }

    private func save() {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (MusicVideoFeature.apiKey ?? "") else { return }
        MusicVideoFeature.apiKey = trimmed
        notify()
    }

    private func saveBackup() {
        let trimmed = backupKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (MusicVideoFeature.backupAPIKey ?? "") else { return }
        MusicVideoFeature.backupAPIKey = trimmed
        notify()
    }

    private func notify() {
        MusicVideoPlayer.shared.refresh()
        MotionArtworkState.shared.refresh(for: MusicPlayerService.shared.currentSong)
    }
}

/// Hears every touch in a window without taking part: the video's follow
/// loop speeds up before whatever the touch moves starts moving.
private final class TouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private let onTouch: () -> Void

    init(onTouch: @escaping () -> Void) {
        self.onTouch = onTouch
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        onTouch()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .failed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool { false }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { false }
}

// MARK: - Full screen

/// Whether the full screen's controls show (a tap, or a few seconds of
/// playback hides them).
@MainActor
final class MusicVideoChrome: ObservableObject {
    @Published var isVisible = true
    @Published var isScrubbing = false
    /// Sideways, the synced lyrics swiped in from a side: the transport
    /// moves to the middle of what's left.
    @Published var lyricsShift: CGFloat = 0
    /// The lyrics' room on each side: the bars keep out of it.
    @Published var lyricsLeading: CGFloat = 0
    @Published var lyricsTrailing: CGFloat = 0
    /// Up Next beside the lyrics, too.
    @Published var showsQueue = false
    /// The two leave no room for the controls.
    @Published var isCrowded = false
}

/// Up Next over a full screen video, beside the lyrics.
private struct MusicVideoQueue: View {
    @ObservedObject var chrome: MusicVideoChrome

    var body: some View {
        PlayerQueuePanel(playerVM: AppModel.shared.playerVM, inset: 20, top: 16, isShown: chrome.showsQueue, swipesToDelete: false)
            .preferredColorScheme(.dark)
    }
}

/// VibePod's own full screen for a music video: the video alone on black,
/// in a window of its own over the app. It plays no sound (the song does,
/// from its file) and rotates freely. It opens out of the cover and flies
/// back into it; a swipe down closes it.
final class MusicVideoFullScreenController: UIViewController, UIGestureRecognizerDelegate {
    private let start: (frame: CGRect, radius: CGFloat)?
    private var lastSize: CGSize?
    private let backdrop = UIView()
    private let host = MusicVideoHostView(role: .fullScreen)
    private let chrome = MusicVideoChrome()
    private var controls: UIHostingController<MusicVideoFullScreenControls>!
    private var chromeObservation: AnyCancellable?
    private var hideTimer: Timer?
    /// Laid out by itself (not opening, closing, dragged nor rotating).
    private var isSettled = false
    private var isClosing = false
    private var isTurning = false
    /// Its opening animation is through (or was cut short by a turn).
    private var hasOpened = false
    private var isDragged = false
    /// Sideways: the synced lyrics, swiped in from the left or right edge
    /// over a shade on that side, and swiped back out.
    private let lyricsShade = UIView()
    private let lyricsShadeGradient = CAGradientLayer()
    private let lyricsPanel = UIView()
    private let lyricsPanelMask = CAGradientLayer()
    private var lyricsHost: UIHostingController<LyricsView>?
    private var lyricsPan: UIPanGestureRecognizer!
    /// The side they're on (or coming from): true on the right.
    private var lyricsOnRight = false
    /// 0 hidden, 1 shown.
    private var lyricsProgress: CGFloat = 0
    /// Swiped further the same way: Up Next comes in from the edge, pushing
    /// the lyrics towards the middle.
    private let queuePanel = UIView()
    private var queueHost: UIHostingController<MusicVideoQueue>?
    /// 0 hidden, 1 shown (only over shown lyrics).
    private var queueProgress: CGFloat = 0
    /// What a swipe started from: 0 the video alone, 1 the lyrics, 2 with
    /// Up Next.
    private var sideStage = 0
    /// Between two songs: the next one's cover and title while its video
    /// loads, over the video's place and under the controls.
    private let interlude = UIView()
    private let interludeModel = MusicVideoInterlude()
    private var interludeCard: UIHostingController<MusicVideoInterludeCard>!
    /// The last song's last frame, going as the card comes.
    private let outgoingFrame = UIImageView()
    private var isBridging = false
    /// The lyrics were beside the video when the song changed: put away
    /// over the next song's card, back once its video plays.
    private var lyricsAwayForBridge = false
    /// Not on its way out.
    var canBridge: Bool { isViewLoaded && !isClosing }

    init(start: (frame: CGRect, radius: CGFloat)?) {
        self.start = start
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }
    override var prefersStatusBarHidden: Bool { !chrome.isVisible }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var prefersHomeIndicatorAutoHidden: Bool { !chrome.isVisible }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        backdrop.backgroundColor = .black
        backdrop.alpha = 0
        view.addSubview(backdrop)
        view.addSubview(host)

        interlude.isUserInteractionEnabled = false
        interlude.alpha = 0
        interlude.clipsToBounds = true
        interlude.layer.cornerCurve = .continuous
        // Over the video, under the lyrics and the controls.
        interlude.layer.zPosition = 5
        // Black under the card: nothing behind ever shows through, even
        // while the card is laid out again (the screen turning).
        interlude.backgroundColor = .black
        view.addSubview(interlude)
        interludeCard = UIHostingController(rootView: MusicVideoInterludeCard(model: interludeModel))
        interludeCard.view.backgroundColor = .clear
        // The whole screen, whatever the safe area says.
        interludeCard.safeAreaRegions = []
        interludeCard.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(interludeCard)
        interlude.addSubview(interludeCard.view)
        interludeCard.didMove(toParent: self)
        outgoingFrame.contentMode = .scaleAspectFill
        outgoingFrame.clipsToBounds = true
        interlude.addSubview(outgoingFrame)

        controls = UIHostingController(rootView: MusicVideoFullScreenControls(
            chrome: chrome,
            onClose: { [weak self] in self?.close() },
            onPictureInPicture: { [weak self] in
                // The video carries on in its window; the full screen goes.
                guard MusicVideoPlayer.shared.startPictureInPicture() else { return }
                self?.close()
            },
            onTap: { [weak self] in
                guard let self else { return }
                // Beside Up Next, a tap on the video puts it away.
                if self.chrome.isCrowded { self.setSide(1, animated: true) } else { self.toggleChrome() }
            },
            onInteraction: { [weak self] in self?.scheduleHide() }))
        controls.view.backgroundColor = .clear
        controls.view.alpha = 0
        // Always drawn over the video, whatever their order.
        controls.view.layer.zPosition = 10
        addChild(controls)
        view.addSubview(controls.view)
        controls.didMove(toParent: self)
        // The video lies between the black and the controls.
        host.carrierBelow = controls.view

        let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)

        lyricsShade.isUserInteractionEnabled = false
        lyricsShade.alpha = 0
        lyricsShade.layer.addSublayer(lyricsShadeGradient)
        lyricsShade.layer.zPosition = 9
        view.addSubview(lyricsShade)
        lyricsPanel.alpha = 0
        lyricsPanel.isHidden = true
        lyricsPanel.layer.zPosition = 11
        lyricsPanel.layer.mask = lyricsPanelMask
        lyricsPanelMask.colors = [UIColor.clear, .black, .black, .clear].map(\.cgColor)
        lyricsPanelMask.locations = [0, 0.08, 0.92, 1]
        view.addSubview(lyricsPanel)
        queuePanel.alpha = 0
        queuePanel.isHidden = true
        queuePanel.layer.zPosition = 11
        view.addSubview(queuePanel)
        lyricsPan = UIPanGestureRecognizer(target: self, action: #selector(lyricsPan(_:)))
        lyricsPan.delegate = self
        view.addGestureRecognizer(lyricsPan)

        chromeObservation = chrome.$isVisible.dropFirst().removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.chromeDidChange() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(videoShapeDidChange), name: MusicVideoPlayer.frameDidChange, object: nil)
    }


    // MARK: Presenting

    /// Over everything in the window the video is in, filling it.
    func present(in container: UIView) {
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.overrideUserInterfaceStyle = .dark
        container.addSubview(view)
        view.layoutIfNeeded()
        open()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backdrop.frame = view.bounds.insetBy(dx: -200, dy: -200)
        controls.view.frame = view.bounds
        // Bounds and center: it may be dragged (a transform).
        interlude.bounds = CGRect(origin: .zero, size: view.bounds.size)
        interlude.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        interludeCard.view.frame = interlude.bounds
        if !isLandscape, lyricsProgress > 0 { setLyrics(shown: false, animated: false) }
        layoutLyrics()
        let size = view.bounds.size
        defer { lastSize = size }
        if let lastSize, !lastSize.isApproximately(size), !isClosing {
            turned(from: lastSize)
        } else if isSettled {
            placeVideo(in: view.bounds)
        }
    }

    private func placeVideo(in bounds: CGRect) {
        host.frame = MusicVideoPlayer.fittedAlways(bounds)
        host.layer.cornerRadius = 0
    }

    /// The cover's place makes sense here when both windows stand the same
    /// way (else the video zooms out of the middle).
    private func usable(_ place: (frame: CGRect, radius: CGFloat)?) -> (frame: CGRect, radius: CGFloat)? {
        guard let place, place.frame.width > 1, place.frame.intersects(view.bounds) else { return nil }
        return place
    }

    private func open() {
        let target = MusicVideoPlayer.fittedAlways(view.bounds)
        if let start = usable(start) {
            host.frame = start.frame
            host.layer.cornerRadius = start.radius
        } else {
            host.frame = target.scaled(0.86)
            host.alpha = 0
            host.layer.cornerRadius = 24
        }
        let player = MusicVideoPlayer.shared
        UIView.performWithoutAnimation { player.holdsFollow = player.placeCarrier(over: host) }
        UIView.animate(springDuration: 0.56, bounce: 0.14, initialSpringVelocity: 0, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.host.frame = target
            self.host.layer.cornerRadius = 0
            self.host.alpha = 1
            player.placeCarrier(over: self.host)
        } completion: { _ in
            guard !self.isClosing else { return }
            self.hasOpened = true
            player.holdsFollow = false
            self.isSettled = true
            self.view.setNeedsLayout()
            OrientationLock.isVideoFullScreen = true
        }
        UIView.animate(withDuration: 0.32, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            self.backdrop.alpha = 1
        }
        // The controls once the video has nearly landed, then out of the
        // way while it plays.
        UIView.animate(withDuration: 0.3, delay: 0.22, options: [.curveEaseOut, .allowUserInteraction]) {
            self.controls.view.alpha = 1
            self.setNeedsStatusBarAppearanceUpdate()
        }
        scheduleHide()
    }

    /// Back into the cover it came out of (or fading away when that one
    /// can't be found), then the window goes.
    func close(velocity: CGFloat = 0) {
        guard !isClosing else { return }
        hideTimer?.invalidate()
        // Sideways: into the cover as the page stands now (it's turned
        // too), the app standing up again afterwards if it has to.
        isClosing = true
        isSettled = false
        if isBridging || interlude.alpha > 0 {
            // No video to fly back yet: the card fades away, with it all.
            isBridging = false
            UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                self.view.alpha = 0
            } completion: { _ in
                self.finish()
            }
            MusicVideoPlayer.haptic()
            return
        }
        let player = MusicVideoPlayer.shared
        let place = usable(player.returnFrame(in: view))
        let distance = place.map { abs($0.frame.midY - host.frame.midY) } ?? 1
        let springVelocity = distance > 1 ? velocity / distance : 0
        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.controls.view.alpha = 0
        }
        // The lyrics go before the video moves off under them.
        UIView.animate(withDuration: 0.12, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.lyricsPanel.alpha = 0
            self.queuePanel.alpha = 0
            self.lyricsShade.alpha = 0
        }
        UIView.animate(withDuration: place == nil ? 0.3 : 0.42, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.backdrop.alpha = 0
        }
        player.holdsFollow = player.placeCarrier(over: host)
        UIView.animate(springDuration: 0.5, bounce: place == nil ? 0 : 0.1, initialSpringVelocity: springVelocity, delay: 0, options: [.beginFromCurrentState]) {
            if let place {
                self.host.frame = place.frame
                self.host.layer.cornerRadius = place.radius
            } else {
                self.host.frame = self.host.frame.scaled(0.86)
                self.host.layer.cornerRadius = 24
                self.host.alpha = 0
            }
            player.placeCarrier(over: self.host)
        } completion: { _ in
            self.finish()
        }
        MusicVideoPlayer.haptic()
    }

    private func finish() {
        // The video goes back to its cover first, over which it lies
        // exactly: only then does this view leave.
        let player = MusicVideoPlayer.shared
        player.holdsFollow = false
        player.fullScreenDidClose()
        DispatchQueue.main.async {
            self.view.removeFromSuperview()
            OrientationLock.refresh()
        }
    }

    // MARK: Between songs

    /// The song changed under the full screen: the next one's cover and
    /// title come over the last frame of the video, until its own plays.
    func bridge(to song: Song, from still: UIImage?) {
        guard canBridge else { return }
        if !isBridging {
            isBridging = true
            if lyricsProgress > 0 {
                lyricsAwayForBridge = true
                setLyrics(shown: false, animated: true)
            }
            let seen = interlude.layer.presentation()?.opacity ?? Float(interlude.alpha)
            if seen < 0.01 {
                // At once over the video (it goes at once): its last
                // frame, exactly where it was.
                interlude.layer.removeAllAnimations()
                interlude.alpha = 1
                interludeCard.view.alpha = 0
                interludeCard.view.transform = .identity
                outgoingFrame.layer.removeAllAnimations()
                outgoingFrame.image = still
                outgoingFrame.transform = .identity
                outgoingFrame.bounds = CGRect(origin: .zero, size: host.bounds.size)
                outgoingFrame.center = host.center
                outgoingFrame.alpha = still == nil ? 0 : 1
            }
        }
        withAnimation(.spring(duration: 0.7, bounce: 0.12)) { interludeModel.song = song }
        UIView.animate(withDuration: 0.6, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.interlude.alpha = 1
            self.interludeCard.view.alpha = 1
            self.interludeCard.view.transform = .identity
            self.outgoingFrame.alpha = 0
            self.outgoingFrame.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
        }
    }

    /// The next video plays (fading in under the card): the card gives way.
    func endBridge() {
        guard isBridging else { return }
        isBridging = false
        if lyricsAwayForBridge {
            lyricsAwayForBridge = false
            // Unless opened again meanwhile.
            if lyricsProgress == 0 { setLyrics(shown: true, animated: true) }
        }
        UIView.animate(withDuration: 0.55, delay: 0.1, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.interlude.alpha = 0
            self.interludeCard.view.transform = CGAffineTransform(scaleX: 1.04, y: 1.04)
        } completion: { _ in
            guard !self.isBridging else { return }
            self.outgoingFrame.image = nil
            self.interludeModel.song = nil
            self.interludeCard.view.transform = .identity
        }
    }

    // MARK: Rotation

    /// Laid out again at another size: the screen turning, inside its own
    /// animation, which the video follows.
    private func turned(from old: CGSize) {
        let size = view.bounds.size
        let duration = UIView.inheritedAnimationDuration
        let wasSettled = isSettled || isTurning
        isTurning = true
        isSettled = false
        let player = MusicVideoPlayer.shared
        // The screen turns about its middle: what's seen now, in the new
        // bounds, sits that much further.
        let shift = CGPoint(x: (size.width - old.width) / 2, y: (size.height - old.height) / 2)
        placeVideo(in: view.bounds)
        player.holdsFollow = player.placeCarrier(over: host, shift: shift)
        turnID += 1
        let id = turnID
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) {
            guard id == self.turnID, !self.isClosing else { return }
            player.holdsFollow = false
            self.isTurning = false
            // A turn during the opening (held sideways, it opens upright,
            // then turns) cut it short: settled all the same, else the
            // side swipe for the lyrics never began.
            self.isSettled = wasSettled || (self.hasOpened && !self.isDragged)
            self.view.setNeedsLayout()
        }
    }

    private var turnID = 0

    @objc private func videoShapeDidChange() {
        guard isSettled else { return }
        UIView.animate(springDuration: 0.4, bounce: 0) { self.placeVideo(in: self.view.bounds) }
    }

    // MARK: Swipe down

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, !isClosing, !chrome.isScrubbing else { return false }
        let velocity = pan.velocity(in: view)
        if pan === lyricsPan { return lyricsPanShouldBegin(pan) }
        // Scrolling the lyrics isn't closing.
        if lyricsProgress > 0, lyricsPanel.frame.contains(pan.location(in: view)) { return false }
        if queueProgress > 0, queuePanel.frame.contains(pan.location(in: view)) { return false }
        return velocity.y > 0 && velocity.y > abs(velocity.x)
    }

    @objc private func pan(_ pan: UIPanGestureRecognizer) {
        let resting = MusicVideoPlayer.fittedAlways(view.bounds)
        let translation = pan.translation(in: view)
        let progress = max(0, min(1, translation.y / max(1, view.bounds.height * 0.6)))
        switch pan.state {
        case .began:
            isSettled = false
            isDragged = true
            hideTimer?.invalidate()
            MusicVideoPlayer.shared.holdsFollow = MusicVideoPlayer.shared.placeCarrier(over: host)
            UIView.animate(withDuration: 0.18) { self.controls.view.alpha = 0 }
        case .changed:
            // Follows the finger, shrinking a little, the black clearing.
            let scale = 1 - progress * 0.32
            let size = CGSize(width: resting.width * scale, height: resting.height * scale)
            let center = CGPoint(x: resting.midX + translation.x * 0.6, y: resting.midY + max(0, translation.y) - (resting.height - size.height) * 0.15 + min(0, translation.y) * 0.2)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            host.frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
            host.layer.cornerRadius = progress * 36
            backdrop.alpha = 1 - progress * 0.85
            if isBridging {
                // The card goes with the finger, as the video would.
                interlude.transform = CGAffineTransform(translationX: center.x - resting.midX, y: center.y - resting.midY).scaledBy(x: scale, y: scale)
                interlude.layer.cornerRadius = progress * 36 / max(0.01, scale)
            }
            // The lyrics beside it give way at once, not once it's let go.
            let lyricsAlpha = lyricsProgress * max(0, 1 - progress * 2.5)
            lyricsPanel.alpha = lyricsAlpha
            queuePanel.alpha = queueProgress * lyricsAlpha
            lyricsShade.alpha = lyricsAlpha
            MusicVideoPlayer.shared.placeCarrier(over: host)
            CATransaction.commit()
        case .ended, .cancelled, .failed:
            isDragged = false
            let velocity = pan.velocity(in: view).y
            if pan.state == .ended && (translation.y > 120 || velocity > 800) {
                close(velocity: velocity)
            } else {
                UIView.animate(springDuration: 0.45, bounce: 0.18, initialSpringVelocity: 0, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.host.frame = resting
                    self.host.layer.cornerRadius = 0
                    self.backdrop.alpha = 1
                    self.interlude.transform = .identity
                    self.interlude.layer.cornerRadius = 0
                    self.lyricsPanel.alpha = self.lyricsProgress
                    self.queuePanel.alpha = self.queueProgress
                    self.lyricsShade.alpha = self.lyricsProgress
                    if self.chrome.isVisible { self.controls.view.alpha = 1 }
                    MusicVideoPlayer.shared.placeCarrier(over: self.host)
                } completion: { _ in
                    guard !self.isClosing else { return }
                    MusicVideoPlayer.shared.holdsFollow = false
                    self.isSettled = true
                    self.view.setNeedsLayout()
                }
                if chrome.isVisible { scheduleHide() }
            }
        default:
            break
        }
    }

    // MARK: Lyrics

    private var isLandscape: Bool { view.bounds.width > view.bounds.height }

    /// As wide as an upright phone's lyrics, at most.
    private var lyricsWidth: CGFloat {
        min(max(view.bounds.width * 0.42, 300), 420) + (lyricsOnRight ? view.safeAreaInsets.right : view.safeAreaInsets.left)
    }

    /// Up Next's column, without the screen's edge.
    private var queueWidth: CGFloat {
        min(max(view.bounds.width * 0.4, 300), 400)
    }

    private var leavesNoRoomForControls: Bool {
        view.bounds.width - lyricsWidth - queueWidth < 380
    }

    private func layoutLyrics() {
        // On their way out with the video: laid out again as it's pulled
        // down or flies back, they came back over the player.
        guard !isClosing, !isDragged else { return }
        let bounds = view.bounds
        let width = lyricsWidth
        let insets = view.safeAreaInsets
        // The whole height: the close button, title and timeline move to
        // the other side.
        let top: CGFloat = 0
        let bottom: CGFloat = 0
        let shown = CGRect(x: lyricsOnRight ? bounds.width - width : 0, y: top, width: width, height: max(0, bounds.height - top - bottom))
        let offset = (1 - lyricsProgress) * width * 0.5 * (lyricsOnRight ? 1 : -1)
        let pushed = queueProgress * queueWidth * (lyricsOnRight ? -1 : 1)
        lyricsPanel.frame = shown.offsetBy(dx: offset + pushed, dy: 0)
        // The lyrics keep off the screen's rounded edge and notch.
        let edge = lyricsOnRight ? insets.right : insets.left
        lyricsHost?.view.frame = lyricsPanel.bounds.inset(by: UIEdgeInsets(top: insets.top, left: lyricsOnRight ? 0 : edge, bottom: 0, right: lyricsOnRight ? edge : 0))
        // Right against the lyrics' outer side, which it pushes.
        let column = queueWidth + edge
        queuePanel.frame = CGRect(x: lyricsOnRight ? bounds.width - queueProgress * column : (queueProgress - 1) * column, y: 0, width: column, height: bounds.height)
        queueHost?.view.frame = queuePanel.bounds.inset(by: UIEdgeInsets(top: insets.top, left: lyricsOnRight ? 0 : edge, bottom: 0, right: lyricsOnRight ? edge : 0))
        queuePanel.alpha = queueProgress
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lyricsPanelMask.frame = lyricsPanel.bounds
        let shaded = width * 1.5 + queueProgress * queueWidth
        lyricsShade.frame = CGRect(x: lyricsOnRight ? bounds.width - shaded : 0, y: 0, width: shaded, height: bounds.height)
        lyricsShadeGradient.frame = lyricsShade.bounds
        let dark = UIColor.black.withAlphaComponent(0.62).cgColor, mid = UIColor.black.withAlphaComponent(0.4).cgColor, clear = UIColor.clear.cgColor
        lyricsShadeGradient.colors = lyricsOnRight ? [clear, mid, dark] : [dark, mid, clear]
        lyricsShadeGradient.locations = lyricsOnRight ? [0, 0.45, 1] : [0, 0.55, 1]
        lyricsShadeGradient.startPoint = CGPoint(x: 0, y: 0.5)
        lyricsShadeGradient.endPoint = CGPoint(x: 1, y: 0.5)
        CATransaction.commit()
        lyricsPanel.alpha = lyricsProgress
        lyricsShade.alpha = lyricsProgress
    }

    /// Built the first time they're swiped in.
    private func ensureLyricsHost() {
        guard lyricsHost == nil else { return }
        let host = UIHostingController(rootView: LyricsView(playerVM: AppModel.shared.playerVM, isOverlay: true))
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        addChild(host)
        lyricsPanel.addSubview(host.view)
        host.didMove(toParent: self)
        lyricsHost = host
    }

    private func ensureQueueHost() {
        guard queueHost == nil else { return }
        let host = UIHostingController(rootView: MusicVideoQueue(chrome: chrome))
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        addChild(host)
        queuePanel.addSubview(host.view)
        host.didMove(toParent: self)
        queueHost = host
    }

    private func lyricsPanShouldBegin(_ pan: UIPanGestureRecognizer) -> Bool {
        guard isLandscape, isSettled || lyricsProgress > 0 else { return false }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) else { return false }
        if lyricsProgress > 0 {
            // Back the way they came, or further in for Up Next.
            return sideStage < 2 || (lyricsOnRight ? velocity.x > 0 : velocity.x < 0)
        }
        // From near an edge, inwards.
        let x = pan.location(in: view).x - pan.translation(in: view).x
        let insets = view.safeAreaInsets
        if x < insets.left + 80, velocity.x > 0 { lyricsOnRight = false; return true }
        if x > view.bounds.width - insets.right - 80, velocity.x < 0 { lyricsOnRight = true; return true }
        return false
    }

    /// Swiping the lyrics back out starts on them: their scrolling would
    /// take the touch first (the panel stuck, then late). Both are
    /// recognized, and the scrolling stops once the side swipe begins.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === lyricsPan, lyricsProgress > 0,
              let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer,
              scroll.isDescendant(of: lyricsPanel) || scroll.isDescendant(of: queuePanel) else { return false }
        return true
    }

    /// The lyrics' scrolling, given up for the side swipe (until it ends).
    private var heldScrolling: [UIPanGestureRecognizer] = []

    private func holdLyricsScrolling(_ holds: Bool) {
        guard holds else {
            heldScrolling.forEach { $0.isEnabled = true }
            heldScrolling = []
            return
        }
        var pending: [UIView] = [lyricsPanel, queuePanel]
        while let view = pending.popLast() {
            if let scroll = view as? UIScrollView, scroll.panGestureRecognizer.isEnabled {
                scroll.panGestureRecognizer.isEnabled = false
                heldScrolling.append(scroll.panGestureRecognizer)
            }
            pending.append(contentsOf: view.subviews)
        }
    }

    @objc private func lyricsPan(_ pan: UIPanGestureRecognizer) {
        let inward = pan.translation(in: view).x * (lyricsOnRight ? -1 : 1)
        // One step a swipe, either way.
        let further = sideStage == 0 || (sideStage == 1 && inward > 0)
        let step = (sideStage == 0 || (sideStage == 1 && !further)) ? lyricsWidth : queueWidth
        switch pan.state {
        case .began:
            if lyricsProgress > 0 { holdLyricsScrolling(true) }
            ensureLyricsHost()
            lyricsPanel.isHidden = false
            if sideStage == 1, pan.velocity(in: view).x * (lyricsOnRight ? -1 : 1) > 0 {
                ensureQueueHost()
                chrome.showsQueue = true
            }
            layoutLyrics()
        case .changed:
            if further, sideStage == 1 {
                ensureQueueHost()
                queuePanel.isHidden = false
            }
            let reach = max(CGFloat(max(0, sideStage - 1)), min(CGFloat(min(2, sideStage + 1)), CGFloat(sideStage) + inward / step))
            lyricsProgress = min(1, reach)
            queueProgress = max(0, reach - 1)
            layoutLyrics()
            // Out of the way before the lyrics reach them.
            let crowded = queueProgress > 0.04 && leavesNoRoomForControls
            if chrome.isCrowded != crowded {
                withAnimation(.easeOut(duration: 0.15)) { chrome.isCrowded = crowded }
            }
        case .ended, .cancelled, .failed:
            holdLyricsScrolling(false)
            let speed = pan.velocity(in: view).x * (lyricsOnRight ? -1 : 1)
            let upper = min(2, further ? sideStage + 1 : sideStage), lower = further ? sideStage : max(0, sideStage - 1)
            let halfway = lyricsProgress + queueProgress > (CGFloat(upper) + CGFloat(lower)) / 2
            let target = pan.state != .ended ? sideStage : speed > 400 ? upper : speed < -400 ? lower : halfway ? upper : lower
            setSide(target, animated: true, velocity: speed / step)
        default:
            break
        }
    }

    private func setLyrics(shown: Bool, animated: Bool) {
        setSide(shown ? 1 : 0, animated: animated)
    }

    /// 0 the video alone, 1 the lyrics beside it, 2 Up Next as well.
    private func setSide(_ stage: Int, animated: Bool, velocity: CGFloat = 0) {
        if stage > 0 { ensureLyricsHost(); lyricsPanel.isHidden = false }
        if stage > 1 { ensureQueueHost(); queuePanel.isHidden = false }
        let changed = stage != sideStage
        sideStage = stage
        lyricsProgress = stage > 0 ? 1 : 0
        queueProgress = stage > 1 ? 1 : 0
        let settle = {
            if self.sideStage == 0, self.lyricsProgress == 0 { self.lyricsPanel.isHidden = true }
            if self.sideStage < 2, self.queueProgress == 0 { self.queuePanel.isHidden = true }
        }
        if animated {
            UIView.animate(springDuration: 0.42, bounce: 0.08, initialSpringVelocity: abs(velocity), delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.layoutLyrics()
            } completion: { _ in
                settle()
            }
        } else {
            layoutLyrics()
            settle()
        }
        let edge = lyricsOnRight ? view.safeAreaInsets.right : view.safeAreaInsets.left
        let taken = stage == 0 ? 0 : lyricsWidth + (stage > 1 ? queueWidth : 0)
        let crowded = stage > 1 && leavesNoRoomForControls
        let room = stage == 0 ? 0 : taken - edge - 8
        withAnimation(.spring(duration: 0.42, bounce: 0.08)) {
            chrome.showsQueue = stage > 1
            chrome.isCrowded = crowded
            // Crowded, they fade where they were.
            if !crowded {
                chrome.lyricsShift = taken / 2 * (lyricsOnRight ? -1 : 1)
                chrome.lyricsLeading = lyricsOnRight ? 0 : room
                chrome.lyricsTrailing = lyricsOnRight ? room : 0
            }
        }
        if changed { UISelectionFeedbackGenerator().selectionChanged() }
    }

    // MARK: Controls

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.25)) { chrome.isVisible.toggle() }
        if chrome.isVisible { scheduleHide() } else { hideTimer?.invalidate() }
    }

    /// Hidden after a few seconds of playback without a touch.
    private func scheduleHide() {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 3.2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, MusicPlayerService.shared.isPlaying, !self.chrome.isScrubbing, !self.isClosing else { return }
                withAnimation(.easeInOut(duration: 0.35)) { self.chrome.isVisible = false }
            }
        }
    }

    private func chromeDidChange() {
        UIView.animate(withDuration: 0.25) { self.setNeedsStatusBarAppearanceUpdate() }
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }
}

private extension CGRect {
    func scaled(_ factor: CGFloat) -> CGRect {
        let size = CGSize(width: width * factor, height: height * factor)
        return CGRect(x: midX - size.width / 2, y: midY - size.height / 2, width: size.width, height: size.height)
    }
}

private extension CGSize {
    func isApproximately(_ other: CGSize) -> Bool {
        abs(width - other.width) < 1 && abs(height - other.height) < 1
    }
}

/// The player's banners, in front of the video (which is drawn over the
/// app's views): a layer of their own just above it, following the player.
struct InFrontOfVideo<Content: View>: UIViewRepresentable {
    /// Something shows: followed frame by frame meanwhile.
    let isActive: Bool
    @ViewBuilder let content: Content

    func makeUIView(context: Context) -> VideoFrontAnchor {
        let anchor = VideoFrontAnchor()
        anchor.isUserInteractionEnabled = false
        return anchor
    }

    func updateUIView(_ anchor: VideoFrontAnchor, context: Context) {
        let layer = anchor.front
        layer.set(AnyView(
            content
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { [weak layer] in layer?.contentFrame = $0 }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .ignoresSafeArea()
                .environment(\.colorScheme, .dark)
        ), animation: context.transaction.animation)
        anchor.isActive = isActive
    }

    static func dismantleUIView(_ anchor: VideoFrontAnchor, coordinator: ()) {
        anchor.stop()
        anchor.front.removeFromSuperview()
    }
}

final class VideoFrontLayer: UIView {
    fileprivate(set) static weak var current: VideoFrontLayer?
    /// In the window's coordinates: touches elsewhere go through.
    var contentFrame = CGRect.zero
    private let hosting = UIHostingController(rootView: AnyView(EmptyView()))

    override init(frame: CGRect) {
        super.init(frame: frame)
        hosting.safeAreaRegions = []
        hosting.view.backgroundColor = .clear
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hosting.view.frame = bounds
        addSubview(hosting.view)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ view: AnyView, animation: Animation?) {
        withAnimation(animation) { hosting.rootView = view }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        alpha > 0.5 && contentFrame.height > 1 && contentFrame.contains(convert(point, to: nil))
    }
}

final class VideoFrontAnchor: UIView {
    let front = VideoFrontLayer()
    private var link: CADisplayLink?
    private var idleSince: CFTimeInterval?

    var isActive = false {
        didSet {
            idleSince = isActive ? nil : (idleSince ?? CACurrentMediaTime())
            if isActive { start() }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() } else if isActive { start() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        place()
    }

    private func start() {
        guard link == nil, window != nil else { return }
        place()
        let link = CADisplayLink(target: Proxy(self), selector: #selector(Proxy.tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    fileprivate func tick() {
        place()
        // Until the last banner has slid away.
        if let idleSince, CACurrentMediaTime() - idleSince > 1 { stop() }
    }

    private func place() {
        guard window != nil, bounds.width > 0, let container = MusicVideoPlayer.container(of: self) else { return }
        VideoFrontLayer.current = front
        if front.superview !== container { container.addSubview(front) }
        // Set by its center: the player shrinks as it is dragged.
        let frame = convert(bounds, to: container)
        if front.bounds.size != bounds.size { front.bounds = CGRect(origin: .zero, size: bounds.size) }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if front.center != center { front.center = center }
        let scale = frame.width / bounds.width
        let transform = abs(scale - 1) < 0.001 ? CGAffineTransform.identity : CGAffineTransform(scaleX: scale, y: scale)
        if front.transform != transform { front.transform = transform }
        var alpha: CGFloat = MusicVideoPlayer.shared.isCovered ? 0 : 1
        var view: UIView? = self
        while let current = view, current !== container {
            alpha *= current.isHidden ? 0 : current.alpha
            view = current.superview
        }
        if abs(front.alpha - alpha) > 0.001 { front.alpha = alpha }
    }

    /// The link would hold the view otherwise.
    private final class Proxy: NSObject {
        weak var anchor: VideoFrontAnchor?
        init(_ anchor: VideoFrontAnchor) { self.anchor = anchor }
        @MainActor @objc func tick(_ link: CADisplayLink) {
            guard let anchor else { return link.invalidate() }
            anchor.tick()
        }
    }
}

/// What the player shows in a video's frame until the next one plays.
final class MusicVideoCarryModel: ObservableObject {
    @Published var song: Song?
    @Published var size = CGSize(width: 360, height: 202)
    @Published var showsProgress = false
    /// In the mini player: the cover alone.
    @Published var isSmall = false
}

/// The next song in the last video's frame: its cover and title over its
/// blurred colors, as between two songs in full screen.
struct MusicVideoCarryCard: View {
    @ObservedObject var model: MusicVideoCarryModel

    /// The one size it is laid out at, for this shape: scaled to its place.
    static func canvas(aspect: CGFloat) -> CGSize {
        let aspect = max(0.3, aspect), side: CGFloat = UIDevice.current.userInterfaceIdiom == .phone ? 360 : 600
        return aspect >= 1 ? CGSize(width: side, height: side / aspect) : CGSize(width: side * aspect, height: side)
    }

    var body: some View {
        MusicVideoCarryPage(song: model.song, size: model.size, showsProgress: model.showsProgress, isSmall: model.isSmall)
    }
}

struct MusicVideoCarryPage: View {
    let song: Song?
    let size: CGSize
    var showsProgress = false
    var isSmall = false

    private var unit: CGFloat { max(size.width, size.height) / 360 }

    private static let backdrops = NSCache<NSString, UIImage>()

    /// The cover's colors: a small decode, blurred once (a live blur costs
    /// every frame, and draws wrong in a still).
    private static func backdrop(for song: Song) -> UIImage? {
        guard let cover = ArtworkImageCache.shared.imageSync(for: song.artworkSource, points: 48) else { return nil }
        let key = "\(song.id)-\(ObjectIdentifier(cover).hashValue)" as NSString
        if let cached = backdrops.object(forKey: key) { return cached }
        guard let cg = cover.cgImage else { return nil }
        let image = CIImage(cgImage: cg)
        let blurred = image.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(image.extent.width) * 0.1)
            .cropped(to: image.extent)
        guard let output = blurContext.createCGImage(blurred, from: image.extent) else { return nil }
        let result = UIImage(cgImage: output)
        backdrops.setObject(result, forKey: key)
        return result
    }

    private static let blurContext = CIContext()

    var body: some View {
        ZStack {
            Color.black
            if let song {
                Group {
                    if let backdrop = Self.backdrop(for: song) {
                        Image(uiImage: backdrop).resizable().interpolation(.high)
                    } else {
                        Color(white: 0.4)
                    }
                }
                    .frame(width: max(size.width, size.height), height: max(size.width, size.height))
                    .scaleEffect(1.2)
                    .opacity(0.85)
                    .overlay(Color.black.opacity(0.3))
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .id(song.id)
                    .transition(.opacity)
                page(of: song)
                    .id(song.id)
                    .transition(.asymmetric(insertion: .scale(scale: 0.9).combined(with: .opacity),
                                            removal: .scale(scale: 1.05).combined(with: .opacity)))
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func page(of song: Song) -> some View {
        let isWide = size.width > size.height * 1.2
        let side = isSmall ? min(size.width, size.height) * 0.84
            : isWide ? min(size.height * 0.62, size.width * 0.38) : min(size.width, size.height) * 0.5
        let layout = isWide ? AnyLayout(HStackLayout(spacing: isSmall ? 0 : 18 * unit)) : AnyLayout(VStackLayout(spacing: isSmall ? 0 : 16 * unit))
        layout {
            ArtworkImage(source: song.artworkSource, cornerRadius: 9 * unit, points: side)
                .frame(width: side, height: side)
                .shadow(color: .black.opacity(0.35), radius: 14 * unit, y: 7 * unit)
            if !isSmall {
                VStack(alignment: isWide ? .leading : .center, spacing: 3 * unit) {
                    Text(song.title.titleDisplay)
                        .font(.system(size: 18 * unit, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(song.artist.artistDisplay)
                        .font(.system(size: 15 * unit))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                        .padding(.top, 8 * unit)
                        .opacity(showsProgress ? 1 : 0)
                }
                .multilineTextAlignment(isWide ? .leading : .center)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, isSmall ? 0 : 24 * unit)
    }
}

/// A neighbour's card, as it will be in the video's place once swiped to.
struct MusicVideoCarryPreview: View {
    let song: Song
    /// The video's size there.
    let size: CGSize

    var body: some View {
        let canvas = MusicVideoCarryCard.canvas(aspect: size.width / max(1, size.height))
        MusicVideoCarryPage(song: song, size: canvas)
            .scaleEffect(size.width / canvas.width)
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// What the full screen shows between two songs.
final class MusicVideoInterlude: ObservableObject {
    @Published var song: Song?
}

/// The next song while its video loads: its cover and title over its
/// blurred colors, like a page of Now Playing.
struct MusicVideoInterludeCard: View {
    @ObservedObject var model: MusicVideoInterlude

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let sideways = size.width > size.height
            let side = min(max(min(size.width, size.height) * (sideways ? 0.5 : 0.64), 140), 340)
            ZStack {
                Color.black
                if let song = model.song {
                    // A small decode, enlarged and blurred: its colors only.
                    ArtworkImage(source: song.artworkSource, cornerRadius: 0, points: 48)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(1.3)
                        .blur(radius: 40, opaque: true)
                        .opacity(0.85)
                        .overlay(Color.black.opacity(0.3))
                        .id(song.id)
                        .transition(.opacity)
                    page(of: song, side: side, sideways: sideways)
                        .id(song.id)
                        .transition(.asymmetric(insertion: .scale(scale: 0.88).combined(with: .opacity),
                                                removal: .scale(scale: 1.05).combined(with: .opacity)))
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func page(of song: Song, side: CGFloat, sideways: Bool) -> some View {
        let cover = ArtworkImage(source: song.artworkSource, cornerRadius: 12, points: side)
            .frame(width: side, height: side)
            .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
        let titles = VStack(alignment: sideways ? .leading : .center, spacing: 4) {
            Text(song.title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Text(song.artist)
                .foregroundStyle(.white.opacity(0.7))
            ProgressView()
                .tint(.white)
                .padding(.top, 14)
        }
        .lineLimit(2)
        .multilineTextAlignment(sideways ? .leading : .center)
        if sideways {
            HStack(spacing: 32) {
                cover
                titles.frame(maxWidth: 300, alignment: .leading)
            }
        } else {
            VStack(spacing: 28) {
                cover
                titles.padding(.horizontal, 32)
            }
        }
    }
}

/// The full screen's controls: closing, the song's own transport (the
/// video follows it) and its timeline, over soft shades.
struct MusicVideoFullScreenControls: View {
    @ObservedObject var chrome: MusicVideoChrome
    @ObservedObject private var player = MusicPlayerService.shared
    let onClose: () -> Void
    let onPictureInPicture: () -> Void
    let onTap: () -> Void
    let onInteraction: () -> Void

    @State private var scrubFraction: Double?
    /// Where the timeline stood when the finger came down: it moves by as
    /// much as the finger does, from there (no jump to the finger).
    @State private var scrubStart: Double?

    var body: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: onTap)
                .accessibilityHidden(true)
            if chrome.isVisible, !chrome.isCrowded {
                shades
                    .allowsHitTesting(false)
                    .transition(.opacity)
                VStack(spacing: 0) {
                    topBar
                    Spacer(minLength: 0)
                    bottomBar
                }
                .padding(.horizontal, 20)
                .padding(.leading, chrome.lyricsLeading)
                .padding(.trailing, chrome.lyricsTrailing)
                .padding(.vertical, 12)
                .transition(.opacity)
                // On the video's middle, which is the screen's.
                transport
                    .offset(x: chrome.lyricsShift)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea(edges: chrome.isVisible ? [] : .all)
        .preferredColorScheme(.dark)
    }

    private var shades: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 160)
            Spacer(minLength: 0)
            LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                .frame(height: 240)
        }
        .ignoresSafeArea()
    }

    private var topBar: some View {
        HStack {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close"))
            Spacer()
            if !MacApp.isActive {
                Button(action: onPictureInPicture) {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .glassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Picture in Picture"))
            }
        }
    }

    private var transport: some View {
        HStack(spacing: 44) {
            transportButton("gobackward.10", label: "Back 10 Seconds", size: 26) { skip(by: -10) }
            Button {
                player.togglePlayPause()
                onInteraction()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 76, height: 76)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(player.isPlaying ? "Pause" : "Play"))
            transportButton("goforward.10", label: "Forward 10 Seconds", size: 26) { skip(by: 10) }
        }
    }

    private func transportButton(_ symbol: String, label: LocalizedStringKey, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button {
            action()
            onInteraction()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .medium))
                .frame(width: 58, height: 58)
                .glassCircle()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let song = player.currentSong {
                VStack(alignment: .leading, spacing: 2) {
                    Text(song.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(song.artist)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.65))
                }
                .lineLimit(1)
            }
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !chrome.isVisible)) { _ in
                timeline
            }
        }
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
    }

    private var timeline: some View {
        let duration = max(player.duration, 0.1)
        let playing = min(1, max(0, player.preciseCurrentTime / duration))
        let fraction = scrubFraction ?? playing
        let shown = fraction * duration
        let scrubbing = scrubFraction != nil
        return VStack(spacing: 6) {
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white.opacity(scrubbing ? 1 : 0.85))
                        .frame(width: max(0, min(width, width * fraction)))
                }
                .frame(height: scrubbing ? 10 : 5)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if scrubStart == nil {
                                scrubStart = playing
                                chrome.isScrubbing = true
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                            let start = scrubStart ?? playing
                            withAnimation(.interactiveSpring(duration: 0.18)) {
                                scrubFraction = min(1, max(0, start + value.translation.width / max(1, width)))
                            }
                        }
                        .onEnded { _ in
                            if let scrubFraction, scrubFraction != scrubStart { player.seek(to: scrubFraction * duration) }
                            scrubStart = nil
                            withAnimation(.spring(duration: 0.3)) { scrubFraction = nil }
                            chrome.isScrubbing = false
                            onInteraction()
                        }
                )
            }
            .frame(height: 28)
            .animation(.spring(duration: 0.3, bounce: 0.2), value: scrubbing)
            HStack {
                Text(Self.clock(shown))
                Spacer()
                Text("-" + Self.clock(max(0, duration - shown)))
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(scrubbing ? 0.95 : 0.6))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityValue(Text(Self.clock(shown)))
    }

    private func skip(by seconds: TimeInterval) {
        let time = player.preciseCurrentTime + seconds
        player.seek(to: min(max(0, time), max(0, player.duration - 0.5)))
    }

    private static func clock(_ time: TimeInterval) -> String {
        let seconds = Int(time.rounded(.down))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private extension View {
    /// The full screen's buttons: white symbols on Liquid Glass.
    func glassCircle() -> some View {
        foregroundStyle(.white)
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: Circle())
    }
}

extension MusicVideoDetection.Source {
    var explanation: LocalizedStringKey {
        switch self {
        case .lyrics: "Lined up with the lyrics in the video’s captions"
        case .chapters: "Set from the chapters in the video’s description"
        case .musicStart: "Set from where the music starts in the video’s captions"
        }
    }
}
