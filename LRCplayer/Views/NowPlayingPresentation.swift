import SwiftUI
import UIKit
import Combine
import TipKit

/// Where the mini player sits on screen, so the Now Playing card can grow out
/// of it and collapse back into it (window coordinates).
@MainActor
final class MiniPlayerGeometry {
    static let shared = MiniPlayerGeometry()
    var frame: CGRect = .zero
    var artworkFrame: CGRect = .zero
    var artworkCornerRadius: CGFloat = 7
    var isInline = false
    /// The real mini player's appearance: its glass switches to light or dark
    /// with what's behind it, and its copy has to follow (the artist name
    /// changed shade on hand-over otherwise).
    var colorScheme: ColorScheme = .dark
    weak var accessoryContainer: UIView?
}

/// While the card morphs out of / into the mini player, the real one's
/// content hides so the card's copy is the only one on screen (the two can't
/// line up while the card dips), and comes back as the card hands over.
@MainActor
final class NowPlayingMorph: ObservableObject {
    static let shared = NowPlayingMorph()
    @Published private(set) var coversMiniPlayer = false
    /// The iPad's floating mini player hides its glass like the accessory's.
    @Published private(set) var hidesFloatingGlass = false
    /// Grabs a closing card back (the app already considers it closed).
    var reopen: (() -> Bool)?
    /// Opens the card straight from a mini player tap, before the app is
    /// told: it learns once the card is moving.
    var open: (() -> Bool)?

    func setCovers(_ covers: Bool, animated: Bool) {
        // The real mini player's glass goes too: the card's own glass stands
        // in for it, and two stacked glasses read greyer than one, so the
        // material visibly changed when the card handed over.
        // It only comes back with `showAccessory()`, in the same frame the
        // card goes away: any overlap of the two blinked.
        // Exactly 0: UIKit draws this glass in a group shared with the tab
        // bar, at full strength for any opacity above 0 and whatever the
        // mask, a second capsule standing still behind the bouncing card.
        // At 0 it takes no touches: the card's `grabBackView` does.
        if covers {
            MiniPlayerGeometry.shared.accessoryContainer?.alpha = 0
            if !hidesFloatingGlass { hidesFloatingGlass = true }
        }
        guard coversMiniPlayer != covers else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.3)) { coversMiniPlayer = covers }
        } else {
            coversMiniPlayer = covers
        }
    }

    func showAccessory() {
        MiniPlayerGeometry.shared.accessoryContainer?.alpha = 1
        if hidesFloatingGlass { hidesFloatingGlass = false }
    }
}

/// Whether the Now Playing card is on screen (opening, open or closing).
/// Its window only hides once closed, so what only the player shows stops
/// following playback from here; it's set before the card's first frame.
@MainActor
final class NowPlayingVisibility: ObservableObject {
    static let shared = NowPlayingVisibility()
    @Published private(set) var isVisible = false
    /// Open and at rest: the card hides the whole app, whose playing bars
    /// rest meanwhile (they kept the screen redrawing under the player).
    @Published private(set) var coversApp = false
    /// The app is on screen: in the background (the phone locked on the
    /// open player), what only the player's screen shows rests.
    @Published private(set) var isAppShown = UIApplication.shared.applicationState != .background
    private var appStateObservers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        func follow(_ name: Notification.Name, shown: Bool) -> NSObjectProtocol {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if self?.isAppShown != shown { self?.isAppShown = shown }
                }
            }
        }
        appStateObservers = [
            follow(UIApplication.didEnterBackgroundNotification, shown: false),
            // Back before its first frame; active covers a launch too.
            follow(UIApplication.willEnterForegroundNotification, shown: true),
            follow(UIApplication.didBecomeActiveNotification, shown: true)
        ]
    }

    fileprivate func set(_ visible: Bool, coversApp covers: Bool) {
        if isVisible != visible { isVisible = visible }
        if coversApp != covers { coversApp = covers }
    }

    /// Runs `action` once the player has shown or hidden: closed, its
    /// window hides with its views still in it (see `UIView.isOnScreen`).
    static func watch(_ action: @escaping @MainActor () -> Void) -> AnyCancellable {
        shared.$isVisible
            .removeDuplicates()
            .dropFirst()
            // Published before it's stored, and before the window hides.
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { action() } }
    }
}

extension UIView {
    /// In a window that shows: the closed player's window is only hidden.
    var isOnScreen: Bool { window.map { !$0.isHidden } ?? false }
}

/// A repeating symbol effect (a playing song's bars) that rests while the
/// full-screen player covers it.
struct UncoveredSymbolEffect<Effect: IndefiniteSymbolEffect & SymbolEffect>: ViewModifier {
    let effect: Effect
    var isActive = true
    @ObservedObject private var visibility = NowPlayingVisibility.shared

    func body(content: Content) -> some View {
        content.symbolEffect(effect, isActive: isActive && !visibility.coversApp)
    }
}

extension View {
    func uncoveredSymbolEffect<Effect: IndefiniteSymbolEffect & SymbolEffect>(_ effect: Effect, isActive: Bool = true) -> some View {
        modifier(UncoveredSymbolEffect(effect: effect, isActive: isActive))
    }
}

/// Presents Now Playing the way Music does: the mini player's capsule expands
/// into the full-screen card while its artwork flies to the large cover, and
/// a downward drag shrinks the card back into the mini player.
struct NowPlayingPresenter<Content: View, Mini: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let artwork: ArtworkSource?
    /// Lyrics mode: the cover flies to the small header artwork instead.
    let showsLyrics: Bool
    @ViewBuilder let content: () -> Content
    /// The mini player's content (for an inline or regular placement), drawn
    /// in the card so it *becomes* the mini player instead of fading over it.
    let mini: (Bool) -> Mini

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.isUserInteractionEnabled = false
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.artwork = artwork
        // Built ahead of time so the first open doesn't pay for the player's
        // first layout or its backdrop.
        coordinator.prepare(content: content, mini: mini)
        coordinator.schedulePrewarm()
        coordinator.playerController?.setArtwork(artwork)
        coordinator.playerController?.showsLyrics = showsLyrics
        coordinator.onDismissed = { isPresented = false }
        coordinator.onPresented = { isPresented = true }
        coordinator.anchor = controller
        NowPlayingMorph.shared.open = { [weak coordinator] in coordinator?.openAhead() ?? false }
        if isPresented {
            coordinator.present(from: controller, content: content, mini: mini)
        } else if !coordinator.isOpeningAhead {
            coordinator.dismiss()
        }
    }

    @MainActor
    final class Coordinator {
        var artwork: ArtworkSource?
        var onDismissed: (() -> Void)?
        var onPresented: (() -> Void)?
        weak var anchor: UIViewController?
        private(set) var playerController: NowPlayingCardController?
        /// Opened by a mini player tap, the app not told yet: an update in
        /// between (the playback clock's) must not close it.
        private(set) var isOpeningAhead = false

        func prepare(content: () -> Content, mini: @escaping (Bool) -> Mini) {
            guard playerController == nil else { return }
            playerController = NowPlayingCardController(rootView: AnyView(content()))
            playerController?.miniProvider = { AnyView(mini($0)) }
        }

        private var prewarmScheduled = false

        /// The player is built in its (hidden) window once the app has
        /// settled after launch: built on the first opening, it held the
        /// card back a good 150 ms, every opening after that being light.
        func schedulePrewarm() {
            guard !prewarmScheduled, playerController?.needsPrewarm == true else { return }
            prewarmScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                // Not mid-scroll: only once the run loop is back at rest.
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated { self?.prewarm() }
                }
            }
        }

        private func prewarm() {
            guard let controller = playerController, controller.needsPrewarm, !isOpeningAhead,
                  UIApplication.shared.applicationState == .active,
                  let window = anchor?.view.window, let scene = window.windowScene else {
                // Tried again on a later update.
                prewarmScheduled = false
                return
            }
            controller.prewarm(in: scene, above: window)
        }

        func present(from anchor: UIViewController, content: () -> Content, mini: @escaping (Bool) -> Mini) {
            prepare(content: content, mini: mini)
            guard let controller = playerController, let window = anchor.view.window, let scene = window.windowScene else { return }
            start(controller, in: scene, above: window)
        }

        /// The card starts growing at once; the app learns the player is open
        /// once its first frames are on their way. Flipping the app's state
        /// first rebuilt the whole tab view, which held the opening back.
        func openAhead() -> Bool {
            guard let controller = playerController, controller.isClosed,
                  let window = anchor?.view.window, let scene = window.windowScene else { return false }
            isOpeningAhead = true
            controller.onMoving = { [weak self] in
                guard let self, self.isOpeningAhead else { return }
                self.isOpeningAhead = false
                self.onPresented?()
            }
            start(controller, in: scene, above: window)
            return true
        }

        private func start(_ controller: NowPlayingCardController, in scene: UIWindowScene, above window: UIWindow) {
            controller.artworkProvider = { [weak self] in self?.artwork }
            controller.setArtwork(artwork)
            controller.onClosing = { [weak self] in self?.onDismissed?() }
            controller.open(in: scene, above: window)
        }

        func dismiss() {
            playerController?.collapse(velocity: 0)
        }
    }
}

/// The player's own window, above the app's. It lets every touch it doesn't
/// need fall through to the app: while the card closes the app is already
/// fully usable (tap a tile, or the mini player to grab the card back).
/// Always dark, like the player it holds, sheets included: it doesn't take
/// the app's mode (see `AppAppearance`).
private final class NowPlayingWindow: UIWindow, FixedAppearanceWindow {
    weak var card: NowPlayingCardController?

    override init(windowScene: UIWindowScene) {
        super.init(windowScene: windowScene)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let card else { return nil }
        if let grab = card.grabBackTarget(at: point) { return grab }
        guard card.acceptsTouches else { return nil }
        let view = super.hitTest(point, with: event)
        return view === rootViewController?.view ? nil : view
    }
}

final class NowPlayingCardController: UIViewController, UIGestureRecognizerDelegate {
    var artworkProvider: (() -> ArtworkSource?)?
    /// Called as soon as the card starts closing (the app is usable from then on).
    var onClosing: (() -> Void)?
    /// Called once, as the card opened by `openAhead` starts growing.
    var onMoving: (() -> Void)?
    var showsLyrics = false
    var miniProvider: ((Bool) -> AnyView)?
    var isClosed: Bool { phase == .hidden }

    private enum Phase {
        case hidden, expanding, shown, dragging, collapsing
    }

    /// Where the flying cover goes, in the player's own (full-screen) space.
    private struct CoverTarget {
        var frame: CGRect
        var cornerRadius: CGFloat
        var shadow: HeroShadow
        /// The full-screen artwork: it melts at the bottom.
        var fades = false
    }

    private let hosting: UIHostingController<AnyView>
    private let cardView = UIView()
    /// Lives in the card rather than the player so the morph never shows an
    /// empty card while the controls fade.
    private let backgroundView = PlayerBackgroundUIView()
    /// Under the card, the same Liquid Glass as the mini player's — unclipped,
    /// with its own capsule corners, so it renders exactly like the real one.
    /// Music's card is glass while it is mini-player-sized: it turns to glass
    /// halfway through closing and opens as glass.
    private let glassView = UIVisualEffectView(effect: UIGlassEffect())
    /// The mini player's title and buttons, hanging from the card's top edge
    /// between the glass and the colors.
    private let miniHosting = UIHostingController(rootView: AnyView(EmptyView()))
    /// The same title and buttons over the colors: Music's are there from
    /// the very first frame of a closing, long before the colors go.
    private let miniOverlay = UIHostingController(rootView: AnyView(EmptyView()))
    /// The app behind the card, a little darker the larger the card is.
    private let dimView = UIView()
    private static let dimming: CGFloat = 0.22
    /// Carries the flying cover along with the card's top edge as it closes.
    private let heroRig = UIView()
    private var miniHostingInline: Bool?
    private var miniHostingScheme: ColorScheme?
    /// Carries the flying cover's shadow (the image view itself clips). Above
    /// the card (in the same coordinates) so it stays solid while the card
    /// dissolves; it shares the card's spring, so it lands with it.
    private let heroContainer = UIView()
    private let heroView = UIImageView()
    /// The playing music video, carried by the flying cover.
    private var heroVideo: MusicVideoHostView?
    private let heroFade = ArtworkFadeMaskView()
    private var phase: Phase = .hidden {
        didSet {
            MusicVideoPlayer.shared.isPlayerPresented = phase != .hidden
            // The cover's tip waits for the opening to land.
            if MusicVideoTip.playerIsOpen != (phase == .shown) { MusicVideoTip.playerIsOpen = phase == .shown }
            NowPlayingVisibility.shared.set(phase != .hidden, coversApp: phase == .shown && !MacApp.isActive)
            frameRateBoost.isActive = phase == .expanding || phase == .dragging || phase == .collapsing
        }
    }
    private let frameRateBoost = FrameRateBoost()
    private var animators: [UIViewPropertyAnimator] = []
    /// The last cover position measured with the player at rest: SwiftUI may
    /// not have laid the cover out yet when an opening starts.
    private var restingTargets: [RestingKey: CoverTarget] = [:]

    /// Resting places per mode and per orientation: turning the phone back
    /// lands the flying cover where it rested before, even when the rebuilt
    /// layout isn't measurable yet.
    private struct RestingKey: Hashable {
        var showsLyrics: Bool
        var isLandscape: Bool
        /// A video's place (shaped like it) never stands in for a cover's.
        var showsVideo: Bool
    }

    private var restingKey: RestingKey {
        RestingKey(showsLyrics: showsLyrics, isLandscape: screenBounds.width > screenBounds.height,
                   showsVideo: MusicVideoPlayer.shared.isShown(for: artworkProvider?()))
    }
    private var dragOffset: CGFloat = 0
    /// How far the finger had gone when the drag was recognized.
    private var dragSlop: CGFloat = 0
    /// The colors' turn against the screen's, in multiples of a quarter turn.
    private var backgroundAngle: CGFloat = 0
    private var phaseToken = UUID()
    private weak var scrollViewUnderTouch: UIScrollView?
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    /// Two fingers on a trackpad (a Mac, an iPad) pull the card down like a drag does.
    private lazy var scrollPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.allowedScrollTypesMask = .continuous
        pan.allowedTouchTypes = []
        return pan
    }()
    private var overlayWindow: NowPlayingWindow?
    private weak var appWindow: UIWindow?

    init(rootView: AnyView) {
        hosting = UIHostingController(rootView: rootView)
        super.init(nibName: nil, bundle: nil)
        NowPlayingMorph.shared.reopen = { [weak self] in
            guard let self, self.phase == .collapsing else { return false }
            self.expand(fromCurrentState: true)
            // Out of the tap's handling (SwiftUI may be mid-update there).
            if let overlay = self.overlayWindow {
                DispatchQueue.main.async { self.makeKeyOnceMoving(overlay) }
            }
            return true
        }
    }

    /// Where the card lands, tapped while it's still closing: opens it again
    /// (the real mini player is away until the hand-over).
    private lazy var grabBackView: UIControl = {
        let control = UIControl()
        control.addAction(UIAction { _ in _ = NowPlayingMorph.shared.reopen?() }, for: .touchDown)
        view.insertSubview(control, at: 0)
        return control
    }()

    fileprivate func grabBackTarget(at point: CGPoint) -> UIView? {
        guard phase == .collapsing, miniFrame.contains(point) else { return nil }
        grabBackView.frame = miniFrame
        return grabBackView
    }

    /// Touches outside the card always reach the app; the card itself takes
    /// them unless it's closing.
    fileprivate var acceptsTouches: Bool {
        presentedViewController != nil || phase == .shown || phase == .dragging || phase == .expanding
    }

    /// Never shown yet: its window and the player in it are still to build.
    var needsPrewarm: Bool { overlayWindow == nil && phase == .hidden }

    /// Builds the player, at rest, in its window kept hidden: the state it's
    /// left in once closed, so the first opening is like every other one.
    func prewarm(in scene: UIWindowScene, above window: UIWindow) {
        guard needsPrewarm else { return }
        let overlay = NowPlayingWindow(windowScene: scene)
        overlay.card = self
        overlay.backgroundColor = .clear
        overlay.windowLevel = window.windowLevel + 1
        overlay.frame = window.frame
        overlay.isHidden = true
        overlay.rootViewController = self
        overlayWindow = overlay
        // A hidden window doesn't take its root view in until it shows.
        if view.superview !== overlay { overlay.addSubview(view) }
        view.frame = overlay.bounds
        restFullScreen()
        view.layoutIfNeeded()
        hosting.view.layoutIfNeeded()
        // The mini player's copy the card starts as, unseen.
        prepareMiniLayer(alpha: 0, glassAlpha: 0)
        glassView.isHidden = true
        // Shown once, unseen (never drawn: hidden again before the frame is
        // committed): a window's first showing hands its root view to UIKit
        // (appearance, the whole player's traits), which held the first
        // opening's first frame.
        overlay.alpha = 0
        overlay.isHidden = false
        overlay.isHidden = true
        overlay.alpha = 1
    }

    /// Applies the presenter's state. Mini-player taps reopen through `reopen`.
    func open(in scene: UIWindowScene, above window: UIWindow) {
        appWindow = window
        switch phase {
        case .hidden:
            let overlay = overlayWindow ?? NowPlayingWindow(windowScene: scene)
            overlay.card = self
            overlay.backgroundColor = .clear
            overlay.windowLevel = window.windowLevel + 1
            if overlay.rootViewController !== self { overlay.rootViewController = self }
            overlayWindow = overlay
            overlay.frame = window.frame
            removeHandOverStill()
            prepareForExpand(in: overlay.bounds)
            overlay.isHidden = false
            // Two frames later, so the card's first look (the mini player)
            // is drawn before it takes the real one's place and grows.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 / 60.0) {
                guard self.phase == .expanding else { return }
                self.expand()
                self.announceMoving()
                self.makeKeyOnceMoving(overlay)
            }
        case .collapsing:
            // isPresented stays true until the closing animation finishes.
            // Unrelated SwiftUI updates (including tab changes) must not
            // interrupt it; only the mini player's explicit reopen can do so.
            break
        case .expanding, .shown, .dragging:
            break
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setArtwork(_ source: ArtworkSource?) {
        loadViewIfNeeded()
        backgroundView.update(source: source, animated: phase != .hidden)
        // Decoded ahead of time: a full-size cover decoded when the finger
        // lifts stalls the flight's first frames.
        if let source, ArtworkImageCache.shared.cachedImage(for: source, points: 340) == nil {
            Task { _ = await ArtworkImageCache.shared.image(for: source, points: 340) }
        }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        // Closed (shown once, unseen, as it's built), it leaves the app's.
        guard phase == .hidden else { return .lightContent }
        return view.window?.windowScene?.statusBarManager?.statusBarStyle ?? .default
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        dimView.backgroundColor = .black
        dimView.isUserInteractionEnabled = false
        dimView.alpha = 0
        dimView.frame = view.bounds
        dimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(dimView)

        // Both hang from their top edge: it moves on its own spring, the
        // height follows on another.
        cardView.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        glassView.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        cardView.clipsToBounds = true
        cardView.layer.cornerCurve = .continuous
        glassView.cornerConfiguration = .capsule(maximumRadius: 55)
        glassView.isUserInteractionEnabled = false
        glassView.isHidden = true
        view.addSubview(glassView)

        addChild(miniHosting)
        miniHosting.view.backgroundColor = .clear
        miniHosting.view.isUserInteractionEnabled = false
        miniHosting.sizingOptions = []
        // Its content would drop below the notch as soon as the card heads
        // for the top of the screen.
        miniHosting.safeAreaRegions = []
        miniHosting.view.alpha = 0
        // Placed by hand (`layoutCardSize`): resized along with the glass
        // too, it was laid out twice for every change of the card's size.
        miniHosting.view.autoresizingMask = []
        // Inside the glass, like the real mini player's content: Liquid Glass
        // gives its text a vibrant treatment (the artist name picks up the
        // colors behind), which a copy outside it didn't get.
        glassView.contentView.addSubview(miniHosting.view)
        miniHosting.didMove(toParent: self)

        view.addSubview(cardView)
        cardView.addSubview(backgroundView)
        // Its fades (opening, closing) blend each layer on its own instead of
        // rendering the whole full-screen view offscreen every frame first.
        backgroundView.layer.allowsGroupOpacity = false

        addChild(hosting)
        hosting.view.backgroundColor = .clear
        hosting.sizingOptions = []
        // Its layout uses the screen's fixed insets (PlayerView.deviceInsets).
        hosting.safeAreaRegions = []
        // Always screen-sized, placed by hand: resized along with the card,
        // the whole player was laid out at the mini player's size (and
        // again at its own) as each opening and closing began.
        hosting.view.autoresizingMask = []
        // Its fades too (in as the card opens, out as it closes): the whole
        // player was drawn offscreen every frame of them first. (The large
        // cover, under the flying one, is hidden meanwhile.)
        hosting.view.layer.allowsGroupOpacity = false
        cardView.addSubview(hosting.view)
        hosting.didMove(toParent: self)

        addChild(miniOverlay)
        miniOverlay.view.backgroundColor = .clear
        miniOverlay.view.isUserInteractionEnabled = false
        miniOverlay.sizingOptions = []
        miniOverlay.safeAreaRegions = []
        miniOverlay.view.alpha = 0
        miniOverlay.view.autoresizingMask = []
        cardView.addSubview(miniOverlay.view)
        miniOverlay.didMove(toParent: self)

        heroView.contentMode = .scaleAspectFill
        heroView.clipsToBounds = true
        heroView.layer.cornerCurve = .continuous
        heroView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        heroContainer.addSubview(heroView)
        heroContainer.layer.shadowColor = UIColor.black.cgColor
        heroContainer.isHidden = true
        heroRig.isUserInteractionEnabled = false
        heroRig.frame = view.bounds
        heroRig.addSubview(heroContainer)
        view.addSubview(heroRig)

        pan.delegate = self
        view.addGestureRecognizer(pan)
        // A trackpad's two fingers: the Mac's, an iPad's keyboard.
        scrollPan.delegate = self
        view.addGestureRecognizer(scrollPan)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Turning, the new page is brought in by the turn itself: put at
        // rest here first, it showed at once over the old one.
        guard phase == .shown, !isTurning else { return }
        restFullScreen()
        // Keep the resting cover position fresh (lyrics mode, pause shrink…).
        rememberRestingTarget()
    }

    private var isTurning = false

    /// The page as it's seen, without its shadows, which are the only black
    /// drawn by itself (the cover is cut out): the old cover's stayed behind
    /// as a dark frame while the cover flew off. Each pixel is only as solid
    /// as it is bright.
    private func pageStill(clearingShadowAround cover: CGRect?) -> UIImage? {
        let bounds = hosting.view.bounds
        let scale = traitCollection.displayScale
        let width = Int((bounds.width * scale).rounded()), height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        UIGraphicsPushContext(context)
        hosting.view.drawHierarchy(in: bounds, afterScreenUpdates: false)
        UIGraphicsPopContext()
        if let cover, let data = context.data {
            // Only as far as the shadow reaches, and not the cover itself.
            let reach = cover.insetBy(dx: -64, dy: -64).offsetBy(dx: 0, dy: 18).union(cover).intersection(bounds)
            let hole = cover.insetBy(dx: 16, dy: 16)
            let pixel = { (value: CGFloat, limit: Int) in min(limit, max(0, Int(value * scale))) }
            let left = pixel(reach.minX, width), right = pixel(reach.maxX, width)
            let holeLeft = max(left, pixel(hole.minX, width)), holeRight = min(right, pixel(hole.maxX, width))
            let holeRows = pixel(hole.minY, height)..<max(pixel(hole.minY, height), pixel(hole.maxY, height))
            let row = context.bytesPerRow / 4
            let pixels = data.bindMemory(to: UInt32.self, capacity: row * height)
            func clear(_ from: Int, _ to: Int) {
                var index = from
                while index < to {
                    let color = pixels[index]
                    let light = max(color & 0xFF, (color >> 8) & 0xFF, (color >> 16) & 0xFF)
                    pixels[index] = (color & 0x00FF_FFFF) | (light << 24)
                    index += 1
                }
            }
            for y in pixel(reach.minY, height)..<max(pixel(reach.minY, height), pixel(reach.maxY, height)) {
                if holeRows.contains(y), holeLeft < holeRight {
                    clear(y * row + left, y * row + holeLeft)
                    clear(y * row + holeRight, y * row + right)
                } else {
                    clear(y * row + left, y * row + right)
                }
            }
        }
        return context.makeImage().map { UIImage(cgImage: $0, scale: scale, orientation: .up) }
    }

    /// Fades over part of the turn, starting with it.
    private static func turnFade(_ values: [Float], at times: [NSNumber], duration: TimeInterval) -> CAAnimation {
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = values
        fade.keyTimes = times
        fade.duration = duration
        return fade
    }

    /// Turning the phone: the cover flies to its new place while the old
    /// layout dissolves into the new one, like Music.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        let turn = coordinator.targetTransform
        backgroundAngle -= atan2(turn.b, turn.a)
        backgroundAngle = (backgroundAngle / (.pi / 2)).rounded() * (.pi / 2)
        guard phase == .shown else { return }

        // The old layout, drawn once from what is on screen (cheap: no
        // extra render pass), stays centered while the screen turns, then
        // fades. A plain image: nothing in it can move or spill out.
        isTurning = true
        let bounds = hosting.view.bounds
        let still = UIImageView()
        still.frame = hosting.view.frame
        still.clipsToBounds = true
        still.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]

        // On a phone the lyrics keep the cover (or video) in sight either
        // way up: it flies too. An iPad's canvas moves its own.
        let origin = showsLyrics && traitCollection.userInterfaceIdiom != .phone ? nil : measureCoverTarget()
        let flies = origin.map {
            prepareHero(at: hosting.view.convert($0.frame, to: view), cornerRadius: $0.cornerRadius, shadow: $0.shadow, fades: $0.fades)
        } == true
        // No cover pages at all while the screen turns: the flying cover
        // stands in for the current one, and the neighbours stay out.
        // Without a flight the real cover stays.
        FullscreenCoverPager.Controller.hidesPages = flies
        still.image = pageStill(clearingShadowAround: flies ? origin?.frame : nil)
        if flies, let origin {
            // The image's own cover is cut out: only the flying one moves.
            let hole = CAShapeLayer()
            let path = UIBezierPath(rect: bounds)
            // A hair wider: its soft edge stayed as a thin outline.
            path.append(UIBezierPath(roundedRect: origin.frame.insetBy(dx: -1, dy: -1), cornerRadius: origin.cornerRadius + 1))
            hole.path = path.cgPath
            hole.fillRule = .evenOdd
            still.layer.mask = hole
        }
        cardView.insertSubview(still, aboveSubview: hosting.view)
        hosting.view.alpha = 0
        // Upright, a video stands in for the cover: the flying one rises
        // out of it turning sideways, and melts into it turning back.
        let videoUpright = MotionArtworkState.shared.videoHidesCover
        let toUpright = size.height > size.width
        // A flying video stays itself all the way.
        if flies, videoUpright, !toUpright, heroVideo == nil { heroContainer.alpha = 0 }

        let duration = max(0.2, coordinator.transitionDuration)
        coordinator.animate(alongsideTransition: { _ in
            // Sideways, the cover's side follows the phone's top: swapped
            // now, it is measured where it lands.
            NotificationCenter.default.post(name: PlayerView.interfaceWillTurn, object: nil)
            self.restFullScreen()
            self.backgroundView.layoutIfNeeded()
            if flies {
                // The new layout fades in where it lands: laid out in this
                // animation, its UIKit pieces just built (the small cover,
                // the video's place) would grow out of a corner, turning.
                UIView.performWithoutAnimation { self.hosting.view.layoutIfNeeded() }
            } else {
                self.hosting.view.layoutIfNeeded()
            }
            // One page goes, then the other comes: both seen at once, their
            // titles and buttons crossed each other.
            UIView.performWithoutAnimation {
                still.alpha = 0
                self.hosting.view.alpha = 1
            }
            self.hosting.view.layer.removeAnimation(forKey: "opacity")
            still.layer.add(Self.turnFade([1, 0, 0], at: [0, 0.45, 1], duration: duration), forKey: "turn")
            self.hosting.view.layer.add(Self.turnFade([0, 0, 1], at: [0, 0.35, 1], duration: duration), forKey: "turn")
            guard flies else { return }
            if videoUpright, self.heroVideo == nil { self.heroContainer.alpha = toUpright ? 0 : 1 }
            if let target = self.measureCoverTarget() ?? self.restingTargets[self.restingKey] {
                // The new cover was just built: it stays hidden under the
                // flight, at once (not fading out along the turn).
                UIView.performWithoutAnimation {
                    PlayerModeTransitionAnchors.nowPlaying.setArtworkViewsHidden(true)
                }
                self.heroContainer.frame = self.hosting.view.convert(target.frame, to: self.view)
                self.heroView.layer.cornerRadius = target.cornerRadius
                self.setHeroFade(size: target.frame.size, fades: target.fades)
                self.turnHeroShadow(to: target, duration: duration)
                // The video turns with this very animation (chasing the
                // flying cover, it lagged a frame behind).
                // Like the flying cover: from where it's seen, no shift.
                if let heroVideo = self.heroVideo {
                    MusicVideoPlayer.shared.turnAlong(to: heroVideo, shift: .zero)
                }
            }
        }, completion: { _ in
            self.isTurning = false
            MusicVideoPlayer.shared.endTurnAlong()
            still.removeFromSuperview()
            guard flies else {
                FullscreenCoverPager.Controller.hidesPages = false
                return self.rememberRestingTarget()
            }
            // The real cover takes over only once the rebuilt layout has
            // settled (a turn upright rebuilds the cover a beat later):
            // until then the flying one stays, and the pages stay hidden.
            DispatchQueue.main.async {
                self.hosting.view.layoutIfNeeded()
                let handOff = {
                    FullscreenCoverPager.Controller.hidesPages = false
                    self.finishHero()
                    self.rememberRestingTarget()
                }
                guard let target = self.measureCoverTarget() else { return handOff() }
                let landed = self.hosting.view.convert(target.frame, to: self.view)
                let hero = self.heroContainer.frame
                guard abs(landed.midX - hero.midX) > 1 || abs(landed.midY - hero.midY) > 1 || abs(landed.width - hero.width) > 1 else {
                    return handOff()
                }
                PlayerModeTransitionAnchors.nowPlaying.setArtworkViewsHidden(true)
                UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0) {
                    self.heroContainer.frame = landed
                    self.heroView.layer.cornerRadius = target.cornerRadius
                    self.setHeroFade(size: landed.size, fades: target.fades)
                } completion: { _ in handOff() }
            }
        })
    }

    private func rememberRestingTarget() {
        if let target = measureCoverTarget() { restingTargets[restingKey] = target }
    }

    private var currentTarget: CoverTarget? {
        measureCoverTarget() ?? restingTargets[restingKey]
    }

    // MARK: Geometry

    private var screenBounds: CGRect { view.bounds }

    private var displayCornerRadius: CGFloat {
        (view.window?.safeAreaInsets.bottom ?? 34) > 0 ? 55 : 0
    }

    /// Where the tab view draws the mini player, read from UIKit: SwiftUI's
    /// global frame is relative to whatever hosts the accessory, which on
    /// iPad isn't always the window (the card closed toward the top).
    private var accessoryFrame: CGRect? {
        guard let container = MiniPlayerGeometry.shared.accessoryContainer,
              container.window != nil, container.bounds.width > 1 else { return nil }
        let frame = container.convert(container.bounds, to: view)
        return screenBounds.intersects(frame) ? frame : nil
    }

    private var miniFrame: CGRect {
        if let frame = accessoryFrame { return frame }
        let frame = MiniPlayerGeometry.shared.frame
        guard frame.width > 1, screenBounds.intersects(frame) else {
            // No visible mini player: collapse toward the bottom edge.
            return CGRect(x: 20, y: screenBounds.maxY - 110, width: screenBounds.width - 40, height: 56)
        }
        return frame
    }

    private var miniArtworkFrame: CGRect {
        let geometry = MiniPlayerGeometry.shared
        let mini = miniFrame
        // Placed by its offset in the mini player: both global frames share
        // whatever origin SwiftUI measured them from.
        let artwork = geometry.artworkFrame.offsetBy(dx: mini.minX - geometry.frame.minX, dy: mini.minY - geometry.frame.minY)
        guard geometry.artworkFrame.width > 1, mini.insetBy(dx: -4, dy: -4).contains(artwork) else {
            return CGRect(x: mini.minX + 10, y: mini.midY - 18, width: 36, height: 36)
        }
        return MusicVideoPlayer.fitted(artwork, for: artworkProvider?())
    }

    /// Where the player hangs inside a card laid out at `card`: full-screen
    /// size, top edge on the card's, centered — so it rises and sinks with the
    /// card like Music's instead of being squashed.
    private func contentOrigin(in card: CGRect) -> CGPoint {
        CGPoint(x: (card.width - screenBounds.width) / 2, y: 0)
    }

    private func layoutCard(_ frame: CGRect) {
        layoutCardSize(frame.size)
        layoutCardPosition(frame)
    }

    /// Size and shape: animated without bounce.
    private func layoutCardSize(_ size: CGSize) {
        cardView.bounds.size = size
        glassView.bounds.size = size
        // Laid out once at the mini player's own size, centered: it only
        // shows while the card is about that wide (it fades out as the card
        // grows, in as it shrinks). Resized with the card, it was laid out
        // again, mid-animation, as each opening and each closing began.
        let mini = miniFrame
        let miniWidth = min(mini.width, size.width)
        // A phone's hangs from the card's left edge, like Music's; an iPad's
        // card is much wider than its mini player.
        let miniX = traitCollection.userInterfaceIdiom == .phone ? 0 : (size.width - miniWidth) / 2
        miniHosting.view.frame = CGRect(x: miniX, y: 0, width: miniWidth, height: mini.height)
        miniOverlay.view.frame = miniHosting.view.frame
        let contentFrame = CGRect(origin: contentOrigin(in: CGRect(origin: .zero, size: size)), size: screenBounds.size)
        // Turned against the screen's own turn, so its colors stay put
        // while the phone rotates.
        let turnedSideways = Int((abs(backgroundAngle) / (.pi / 2)).rounded()) % 2 == 1
        backgroundView.transform = .identity
        backgroundView.bounds.size = turnedSideways
            ? CGSize(width: contentFrame.height, height: contentFrame.width)
            : contentFrame.size
        backgroundView.center = CGPoint(x: contentFrame.midX, y: contentFrame.midY)
        backgroundView.transform = CGAffineTransform(rotationAngle: backgroundAngle)
        hosting.view.frame = contentFrame
    }

    /// Position: the part that dips when the mini player lands, like Music's.
    private func layoutCardPosition(_ frame: CGRect) {
        let top = CGPoint(x: frame.midX, y: frame.minY)
        cardView.center = top
        glassView.center = top
    }

    private func restFullScreen() {
        cardView.transform = .identity
        layoutCard(screenBounds)
        cardView.layer.cornerRadius = 0
        cardView.alpha = 1
        backgroundView.alpha = 1
        hosting.view.alpha = 1
        glassView.isHidden = true
        miniHosting.view.alpha = 0
        miniOverlay.view.alpha = 0
        dimView.alpha = phase == .shown ? Self.dimming : 0
    }

    /// The flying cover back in the screen's own space, where it's seen.
    private func resetHeroRig() {
        let frame = heroRig.convert(heroContainer.frame, to: view)
        heroRig.frame = view.bounds
        heroContainer.frame = frame
    }

    /// Shows the morph's glass and mini player content, matching the real
    /// mini player's current placement. `glassAlpha` 0: ready, unseen.
    private func prepareMiniLayer(alpha: CGFloat, glassAlpha: CGFloat = 1, opening: Bool = false) {
        let inline = MiniPlayerGeometry.shared.isInline
        let scheme = MiniPlayerGeometry.shared.colorScheme
        if miniHostingInline != inline || miniHostingScheme != scheme, let miniProvider {
            miniHostingInline = inline
            miniHostingScheme = scheme
            miniHosting.rootView = AnyView(miniProvider(inline).environment(\.colorScheme, scheme))
            // Over the colors, which are the player's: always dark.
            miniOverlay.rootView = AnyView(miniProvider(inline).environment(\.colorScheme, .dark))
        }
        // The glass too, not just its content: the overlay window is always
        // dark, and a light glass read frostier than the real one in dark
        // mode (and a dark one would in light mode), so the material changed
        // on hand-over.
        glassView.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        miniHosting.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        // Plain regular glass, untinted: exactly the real mini player's, so
        // the material doesn't change when one takes over from the other.
        if glassView.effect == nil { glassView.effect = UIGlassEffect(style: .regular) }
        glassView.layer.removeAnimation(forKey: "hold")
        glassView.alpha = glassAlpha
        glassView.isHidden = false
        miniHosting.view.alpha = alpha
        miniHosting.view.layoutIfNeeded()
        miniOverlay.view.layoutIfNeeded()
    }

    private static func motionHidesLargeCover(_ target: CoverTarget) -> Bool {
        target.shadow != .compact && MotionArtworkState.shared.hidesCover
    }

    /// The cover's frame in the player's own space. Only trusted when it looks
    /// like a laid-out cover (square, on screen, below the status bar).
    private func measureCoverTarget() -> CoverTarget? {
        let anchors = PlayerModeTransitionAnchors.nowPlaying
        // Side by side, the lyrics sit next to the large cover: there's no
        // compact one on screen.
        let compact = showsLyrics ? anchors.compactView.flatMap { $0.window != nil ? $0 : nil } : nil
        guard let anchor = compact ?? anchors.largeView,
              anchor.window != nil, anchor.bounds.width > 20 else { return nil }
        let frame = anchor.convert(anchor.bounds, to: hosting.view)
        let bounds = CGRect(origin: .zero, size: screenBounds.size)
        // The full-screen artwork is as wide as the screen.
        let bleeds = compact == nil && frame.width > bounds.width - 2
        // Only this song's own clip shapes the cover: the previous song's
        // may still be on as the player opens on the next one.
        let source = artworkProvider?()
        let video = MusicVideoPlayer.shared.isShown(for: source)
        guard abs(frame.width - frame.height) < 2 || video, bounds.insetBy(dx: -1, dy: -1).contains(frame), frame.minY > 40 else { return nil }
        if compact != nil { return CoverTarget(frame: MusicVideoPlayer.fitted(frame, for: source), cornerRadius: frame.width > 100 ? 12 : (video ? 6 : 8), shadow: .compact) }
        return bleeds
            ? CoverTarget(frame: frame, cornerRadius: 0, shadow: .none, fades: true)
            : CoverTarget(frame: frame, cornerRadius: 12, shadow: .large)
    }

    private func prepareHero(at frame: CGRect, cornerRadius: CGFloat, shadow: HeroShadow, fades: Bool = false) -> Bool {
        let source = artworkProvider?()
        let carriesVideo = MusicVideoPlayer.shared.isShown(for: source)
        // A song without artwork flies its placeholder: without a flight,
        // the turn let the pager's neighbours slide past, and the cover
        // blinked out of the closing card and into the mini player.
        guard let source,
              let image = (carriesVideo ? MusicVideoPlayer.coverImage(for: source, points: 340) : nil)
                ?? ArtworkImageCache.shared.cachedImage(for: source, points: 340)
                ?? ArtworkImageCache.shared.imageSync(for: source, points: 340)
                ?? Self.placeholderCover as UIImage? else {
            heroContainer.isHidden = true
            return false
        }
        heroView.image = image
        heroContainer.frame = frame
        heroContainer.alpha = 1
        heroView.layer.cornerRadius = cornerRadius
        if carriesVideo, heroVideo == nil {
            let host = MusicVideoHostView(role: .flight)
            host.frame = heroContainer.bounds
            host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            heroContainer.addSubview(host)
            heroVideo = host
        }
        // The video alone flies.
        heroView.isHidden = heroVideo != nil
        setHeroFade(size: frame.size, fades: fades)
        setHeroShadow(shadow)
        // Its shape from here: taken once the flight had begun, it was the
        // landing size's, a box of shadow beside the growing cover.
        heroContainer.layer.shadowPath = UIBezierPath(roundedRect: CGRect(origin: .zero, size: frame.size), cornerRadius: max(cornerRadius, 0.5)).cgPath
        heroContainer.isHidden = false
        // The place's own shadow too: it showed beside the flying cover.
        PathShadow.ShadowView.setAlpha(0, in: hosting.view)
        PlayerModeTransitionAnchors.nowPlaying.setArtworkViewsHidden(true)
        return true
    }

    /// Drawn like `ArtworkImage`'s placeholder (the player's own cover):
    /// what every flying or small copy of a cover without artwork shows.
    static let placeholderCover: UIImage = {
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        let side: CGFloat = 340
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            UIColor.tertiarySystemFill.resolvedColor(with: dark).setFill()
            context.cgContext.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let symbol = UIImage.SymbolConfiguration(pointSize: side * 0.3, weight: .medium)
            guard let note = UIImage(systemName: "music.note", withConfiguration: symbol)?
                .withTintColor(UIColor.tertiaryLabel.resolvedColor(with: dark), renderingMode: .alwaysOriginal) else { return }
            note.draw(at: CGPoint(x: (side - note.size.width) / 2, y: (side - note.size.height) / 2))
        }
    }()

    /// In an animation, the melt follows the flying cover's size.
    private func setHeroFade(size: CGSize, fades: Bool) {
        heroFade.frame = CGRect(origin: .zero, size: size)
        heroFade.fades = fades
        if fades { heroView.mask = heroFade }
        if let heroVideo {
            // The video follows the flight's shape within the same animation.
            heroVideo.layer.cornerRadius = heroView.layer.cornerRadius
            heroContainer.layoutIfNeeded()
            heroVideo.layoutIfNeeded()
        }
    }

    private func finishHero() {
        // The real covers back first: the video, handed back to one of
        // them, finds it shown and lies over it at once (else the cover
        // shows a frame or two).
        PathShadow.ShadowView.setAlpha(1, in: hosting.view)
        PlayerModeTransitionAnchors.nowPlaying.setArtworkViewsHidden(false)
        heroVideo?.removeFromSuperview()
        heroVideo = nil
        resetHeroRig()
        heroView.isHidden = false
        heroContainer.isHidden = true
        heroContainer.layer.removeAllAnimations()
        heroContainer.layer.shadowPath = nil
        heroView.mask = nil
    }

    /// The cover's shadow in each place it sits, so it travels with the
    /// flying cover instead of popping in when the real one takes over.
    enum HeroShadow {
        case mini, compact, large, none

        var values: (opacity: Float, radius: CGFloat, offset: CGFloat) {
            switch self {
            case .mini: (0.18, 1.5, 1)
            // SwiftUI's shadow radius is about twice Core Animation's.
            case .compact: (0.26, 6, 7)
            case .large: (0.32, 14, 18)
            // Same size as the mini player's: only its opacity grows.
            case .none: (0, 1.5, 1)
            }
        }
    }

    private func setHeroShadow(_ shadow: HeroShadow) {
        let values = shadow.values
        let layer = heroContainer.layer
        layer.removeAnimation(forKey: "shadow")
        layer.removeAnimation(forKey: "shadowPath")
        layer.shadowPath = nil
        layer.shadowOpacity = values.opacity
        layer.shadowRadius = values.radius
        layer.shadowOffset = CGSize(width: 0, height: values.offset)
    }

    private func animateHeroShadow(to shadow: HeroShadow, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        let layer = heroContainer.layer
        let values = shadow.values
        let group = CAAnimationGroup()
        group.animations = [
            Self.basic("shadowOpacity", from: layer.shadowOpacity, to: values.opacity),
            Self.basic("shadowRadius", from: layer.shadowRadius, to: values.radius),
            Self.basic("shadowOffset", from: layer.shadowOffset, to: CGSize(width: 0, height: values.offset))
        ]
        group.duration = duration
        group.timingFunction = timing
        layer.shadowOpacity = values.opacity
        layer.shadowRadius = values.radius
        layer.shadowOffset = CGSize(width: 0, height: values.offset)
        layer.add(group, forKey: "shadow")
    }

    /// Opening or closing, the flying cover's shadow is given its shape (a
    /// rounded box, grown with the cover's spring): taken from the cover
    /// itself, it was an extra drawing pass every frame, the playing
    /// video's included.
    private func animateHeroShadowPath(to size: CGSize, cornerRadius: CGFloat, duration: TimeInterval) {
        let layer = heroContainer.layer
        let shape = { (size: CGSize, radius: CGFloat) in
            // A plain box is drawn as another kind of path, which doesn't
            // animate from a rounded one.
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: max(radius, 0.5)).cgPath
        }
        let from = layer.presentation()?.shadowPath ?? layer.shadowPath
            ?? shape(heroContainer.bounds.size, heroView.layer.cornerRadius)
        let path = shape(size, cornerRadius)
        let spring = CASpringAnimation(perceptualDuration: duration, bounce: 0)
        spring.keyPath = "shadowPath"
        spring.fromValue = from
        spring.toValue = path
        spring.duration = spring.settlingDuration
        layer.shadowPath = path
        layer.add(spring, forKey: "shadowPath")
    }

    /// Turning, the shadow keeps the cover's shape all along: with the
    /// turn's own timing, taken from the cover's size. It kept the old
    /// size, a box beside or under the cover.
    private func turnHeroShadow(to target: CoverTarget, duration: TimeInterval) {
        let layer = heroContainer.layer
        let path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: target.frame.size), cornerRadius: max(target.cornerRadius, 0.5)).cgPath
        let resize = ["bounds.size", "bounds"].lazy.compactMap { layer.animation(forKey: $0) as? CABasicAnimation }.first
        let turn = (resize?.copy() as? CABasicAnimation) ?? CABasicAnimation()
        turn.delegate = nil
        turn.keyPath = "shadowPath"
        turn.isAdditive = false
        turn.fromValue = layer.shadowPath
        turn.toValue = path
        if resize == nil { turn.duration = duration }
        layer.shadowPath = path
        layer.add(turn, forKey: "shadowPath")
        animateHeroShadow(to: target.shadow, duration: duration, timing: CAMediaTimingFunction(name: .easeInEaseOut))
    }

    private static func basic(_ keyPath: String, from: Any, to: Any) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        return animation
    }

    // MARK: Timing

    /// Every moving part shares one spring, so nothing drifts apart. Music's
    /// figures (measured frame by frame on a screen recording): ~0.38 s,
    /// three quarters of the way after 0.17 s, no overshoot when opening and a
    /// ~4 pt dip when the mini player lands.
    private func spring(duration: TimeInterval, bounce: CGFloat, velocity: CGFloat = 0) -> UIViewPropertyAnimator {
        let timing = UISpringTimingParameters(duration: duration, bounce: bounce, initialVelocity: CGVector(dx: velocity, dy: velocity))
        return UIViewPropertyAnimator(duration: duration, timingParameters: timing)
    }

    private func run(_ animator: UIViewPropertyAnimator, after delay: TimeInterval = 0) {
        animators.append(animator)
        animator.startAnimation(afterDelay: delay)
    }

    /// The title over the colors: there at once, gone once the glass's own
    /// copy shows through. One animation: two fades in a row on the same
    /// view, the second one cancelled the first.
    private func flashMiniOverlay(for time: TimeInterval) {
        let layer = miniOverlay.view.layer
        let total = time + 0.1
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [layer.presentation()?.opacity ?? 0, 1, 1, 0]
        fade.keyTimes = [0, NSNumber(value: 0.03 / total), NSNumber(value: time / total), 1]
        fade.duration = total
        miniOverlay.view.alpha = 0
        layer.add(fade, forKey: "miniOverlay")
    }

    private func stopAnimations() {
        let overlay = miniOverlay.view.layer
        if overlay.animation(forKey: "miniOverlay") != nil {
            let seen = overlay.presentation()?.opacity ?? 0
            overlay.removeAnimation(forKey: "miniOverlay")
            miniOverlay.view.alpha = CGFloat(seen)
        }
        for animator in animators where animator.state == .active {
            animator.stopAnimation(true)
        }
        animators = []
    }

    /// Springs report completion only once fully at rest, long after the
    /// motion is over to the eye; the phase ends at `time` instead.
    private func after(_ time: TimeInterval, in phase: Phase, _ action: @escaping () -> Void) {
        let token = UUID()
        phaseToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + time) { [weak self] in
            guard let self, self.phaseToken == token, self.phase == phase else { return }
            action()
        }
    }

    // MARK: Expand

    /// Puts the card over the mini player before the first frame.
    func prepareForExpand(in bounds: CGRect) {
        loadViewIfNeeded()
        stopAnimations()
        finishHero()
        phase = .expanding
        view.frame = bounds
        hosting.view.alpha = 0
        backgroundView.alpha = 0
        cardView.alpha = 1
        cardView.transform = .identity
        dragOffset = 0
        let start = miniFrame
        layoutCard(start)
        cardView.layer.cornerRadius = start.height / 2
        // The first frame is a copy of the mini player (glass + content):
        // nothing changes on screen until it starts to grow.
        // It's drawn once unseen, over the real one: a glass's content shows
        // up a frame after the glass (an empty capsule blinked).
        prepareMiniLayer(alpha: 1, glassAlpha: 0.02, opening: true)
    }

    /// `fromCurrentState`: grabbed back while closing — it grows again from
    /// wherever it is, every fade continuing from its current value.
    func expand(fromCurrentState: Bool = false) {
        if fromCurrentState {
            stopAnimations()
            phase = .expanding
            if glassView.effect == nil { glassView.effect = UIGlassEffect(style: .regular) }
            glassView.layer.removeAnimation(forKey: "hold")
            // Already in the corner radius the springs stopped at.
            cardView.layer.removeAnimation(forKey: "cornerCatchUp")
            glassView.alpha = 1
            heroContainer.alpha = 1
            resetHeroRig()
            removeHandOverStill()
        }
        guard phase == .expanding else { return }
        glassView.alpha = 1
        NowPlayingMorph.shared.setCovers(true, animated: false)
        view.layoutIfNeeded()
        hosting.view.layoutIfNeeded()

        if !fromCurrentState {
            let start = miniFrame
            layoutCard(start)
            cardView.layer.cornerRadius = start.height / 2
        }

        let target = currentTarget
        if let target { restingTargets[restingKey] = target }
        let geometry = MiniPlayerGeometry.shared
        var hasHero = !heroContainer.isHidden && fromCurrentState
        if !hasHero, target != nil {
            hasHero = prepareHero(at: miniArtworkFrame, cornerRadius: geometry.artworkCornerRadius, shadow: .mini)
        }

        let duration: TimeInterval = 0.335
        let full = screenBounds
        let size = spring(duration: duration, bounce: 0)
        size.addAnimations {
            self.layoutCardSize(full.size)
            self.cardView.layer.cornerRadius = self.displayCornerRadius
            if hasHero, let target {
                self.heroContainer.bounds.size = target.frame.size
                self.heroView.layer.cornerRadius = target.cornerRadius
                self.setHeroFade(size: target.frame.size, fades: target.fades)
            }
        }
        let position = spring(duration: duration, bounce: 0)
        position.addAnimations {
            self.layoutCardPosition(full)
            if hasHero, let target {
                self.heroContainer.center = CGPoint(x: target.frame.midX, y: target.frame.midY)
            }
        }
        run(size)
        run(position)
        // The mini player's glass grows, its title and buttons give way to the
        // artwork colors, then the controls come in.
        if !fromCurrentState, MiniPlayerGeometry.shared.colorScheme == .dark {
            // Over the glass rather than in it, as it closes: always crisp.
            miniOverlay.view.alpha = 1
            miniHosting.view.alpha = 0
        }
        let titleHold: TimeInterval = fromCurrentState ? 0 : 0.08
        run(UIViewPropertyAnimator(duration: 0.08, curve: .linear) {
            self.miniHosting.view.alpha = 0
            self.miniOverlay.view.alpha = 0
        }, after: titleHold)
        run(UIViewPropertyAnimator(duration: 0.2, curve: .easeInOut) { self.backgroundView.alpha = 1 }, after: 0.05)
        run(UIViewPropertyAnimator(duration: 0.13, curve: .easeOut) { self.hosting.view.alpha = 1 }, after: 0.08)
        run(UIViewPropertyAnimator(duration: duration * 0.8, curve: .easeOut) { self.dimView.alpha = Self.dimming })
        if hasHero, let target {
            animateHeroShadow(to: target.shadow, duration: duration * 0.7, timing: CAMediaTimingFunction(name: .easeOut))
            animateHeroShadowPath(to: target.frame.size, cornerRadius: target.cornerRadius, duration: duration)
            // Back under the cover as it lands, not all at once after.
            // A video's place casts two, the flying one still one of them.
            let alpha: CGFloat = heroVideo != nil ? 0.5 : 1
            run(UIViewPropertyAnimator(duration: 0.16, curve: .easeOut) { PathShadow.ShadowView.setAlpha(alpha, in: self.hosting.view) }, after: duration * 0.75)
            // The motion artwork takes the large cover's place: the flying
            // one melts into it instead of landing.
            if Self.motionHidesLargeCover(target) {
                run(UIViewPropertyAnimator(duration: 0.14, curve: .easeOut) { self.heroContainer.alpha = 0 })
            }
        }
        after(duration * 1.4, in: .expanding) {
            self.stopAnimations()
            self.phase = .shown
            self.finishHero()
            self.restFullScreen()
            self.rememberRestingTarget()
        }
        // Once the colors cover it (0.25 s), the glass under the card stops
        // rendering: a full-screen Liquid Glass drawn for nothing the rest of
        // the way.
        let token = phaseToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.phaseToken == token, self.phase == .expanding else { return }
            self.glassView.isHidden = true
        }
    }

    /// Making a window key walks the whole app (focus, keyboard): only once
    /// the animations are committed, so it never holds their first frame.
    private func makeKeyOnceMoving(_ window: UIWindow) {
        CATransaction.flush()
        window.makeKey()
    }

    /// The app learns the player opened once the card's first frames are
    /// committed: its update (the whole tab view) runs while they play.
    private func announceMoving() {
        guard let onMoving else { return }
        self.onMoving = nil
        CATransaction.flush()
        DispatchQueue.main.async { onMoving() }
    }

    // MARK: Collapse

    func collapse(velocity: CGFloat) {
        guard phase != .collapsing, phase != .hidden else { return }
        let fromDrag = phase == .dragging
        let heroInFlight = phase == .expanding && !heroContainer.isHidden
        // Freezes everything (mid-opening, mid-drag) where it is on screen.
        stopAnimations()
        if !heroInFlight { finishHero() }
        resetHeroRig()
        phase = .collapsing
        // The app takes touches again right away (the card lets them
        // through); it becomes key once the flight is committed. Its state
        // only flips once the card has landed: re-rendering the app the
        // instant the finger lifts stalled the first frames of the flight.

        let current = cardView.frame
        cardView.transform = .identity
        dragOffset = 0
        layoutCard(current)
        cardView.alpha = 1
        // Away from the screen's edges the card takes the screen's corners.
        // Let go after a short drag, its corners were still rounding with
        // it: they get there in a few frames instead of in one.
        let radius = cardView.layer.presentation()?.cornerRadius ?? cardView.layer.cornerRadius
        let cornerLag = fromDrag && current.minY > 0.5 ? min(radius - displayCornerRadius, 0) : 0
        if radius < displayCornerRadius {
            cardView.layer.cornerRadius = displayCornerRadius
        }

        // The glass is the mini player already, under the colors.
        prepareMiniLayer(alpha: 1)
        layoutCard(current)
        NowPlayingMorph.shared.setCovers(true, animated: false)

        let end = miniFrame
        let geometry = MiniPlayerGeometry.shared
        var hasHero = heroInFlight
        heroView.mask = nil
        if !hasHero, let target = currentTarget {
            let origin = contentOrigin(in: current)
            let from = target.frame.offsetBy(dx: current.minX + origin.x, dy: current.minY + origin.y)
            // No melt on the way down: the mask's offscreen pass drew a dark
            // rim around the small cover. The player fades out at once anyway.
            hasHero = prepareHero(at: from, cornerRadius: target.cornerRadius, shadow: target.shadow)
            // No cover was showing over the motion artwork: it comes out of it.
            if hasHero, Self.motionHidesLargeCover(target) {
                heroContainer.alpha = 0
                run(UIViewPropertyAnimator(duration: 0.22, curve: .easeOut) { self.heroContainer.alpha = 1 })
            }
        }
        let heroEnd = miniArtworkFrame

        // Music's own springs, measured frame by frame on a screen recording:
        // the card's top edge drops with the finger's speed, goes ~8 pt past
        // the mini player's place and comes back; the height and the cover
        // shrink on a second one, without bounce, hanging from that edge.
        let duration: TimeInterval = 0.35
        // Relative to the top edge's travel (what the finger drags).
        let travel = max(end.minY - current.minY, 40)
        // The height's bounceless spring drawn as a curve that ends exactly:
        // UIKit cut the spring's tail short, and the bottom rim jumped up the
        // last point. Fitted to the spring where the bottom edge is on screen:
        // any faster there, it ate the dip.
        let size = UIViewPropertyAnimator(
            duration: 0.58,
            timingParameters: UICubicTimingParameters(controlPoint1: CGPoint(x: 0.329, y: 0.962), controlPoint2: CGPoint(x: 0.222, y: 1))
        )
        size.addAnimations {
            self.layoutCardSize(end.size)
            self.cardView.layer.cornerRadius = end.height / 2
        }
        let cover = spring(duration: duration, bounce: 0)
        if hasHero {
            cover.addAnimations {
                self.heroContainer.bounds.size = heroEnd.size
                // Where it goes from the card's edge, which carries it.
                self.heroContainer.center = CGPoint(x: heroEnd.midX, y: heroEnd.midY - (end.minY - current.minY))
                self.heroView.layer.cornerRadius = geometry.artworkCornerRadius
                self.setHeroFade(size: heroEnd.size, fades: false)
            }
        }
        // A fast throw's speed is capped: it made the card slam into the
        // mini player.
        let cappedVelocity = min(max(velocity, 0), 3000)
        let position = spring(duration: 0.32, bounce: 0.19, velocity: min(cappedVelocity / travel, 6))
        position.addAnimations {
            self.layoutCardPosition(end)
            self.heroRig.center.y += end.minY - current.minY
        }
        // Square again: the mask goes, its offscreen pass left a dark rim
        // around the cover in the mini player.
        if hasHero {
            cover.addCompletion { _ in self.heroView.mask = nil }
            run(cover)
        }
        run(size)
        run(position)
        // Added over the size's own animation (after it, so that it isn't
        // replaced by it).
        if cornerLag < 0 {
            let catchUp = CABasicAnimation(keyPath: "cornerRadius")
            catchUp.isAdditive = true
            catchUp.fromValue = cornerLag
            catchUp.toValue = 0
            catchUp.duration = 0.12
            catchUp.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cardView.layer.add(catchUp, forKey: "cornerCatchUp")
        }
        // The mini player's title and buttons are there at once, over the
        // colors; the player's own controls slide out below, fading.
        // Over the lyrics, the player's title is at the top: it goes sooner,
        // or it reads twice.
        run(UIViewPropertyAnimator(duration: showsLyrics ? 0.1 : 0.2, curve: showsLyrics ? .easeOut : .easeIn) { self.hosting.view.alpha = 0 })
        run(UIViewPropertyAnimator(duration: 0.22, curve: .easeOut) { self.dimView.alpha = 0 })
        // The colors melt into the glass on the way down. Over a motion
        // artwork they go sooner: the big video shrinking into the capsule
        // read as a squashed picture.
        let melt: TimeInterval = MotionArtworkState.shared.hidesCover ? 0.16 : 0.24
        run(UIViewPropertyAnimator(duration: melt, curve: .easeInOut) { self.backgroundView.alpha = 0 }, after: melt * 0.15)
        // The glass's own copy (vibrant, like the real one) takes over.
        flashMiniOverlay(for: melt * 0.85)
        if hasHero {
            animateHeroShadow(to: .mini, duration: duration * 0.6, timing: CAMediaTimingFunction(name: .easeInEaseOut))
            animateHeroShadowPath(to: heroEnd.size, cornerRadius: geometry.artworkCornerRadius, duration: duration)
        }
        // Closed from SwiftUI (an update in progress), nothing is committed
        // early.
        if let appWindow {
            if fromDrag { makeKeyOnceMoving(appWindow) } else { appWindow.makeKey() }
        }
        // Hand-over, once the dip has settled. The real mini player can't
        // take over any earlier: the card only reaches its height as the dip
        // ends. The swap itself is a cut (fading either glass dropped its
        // text's vibrancy, so the artist name changed shade), and a still of
        // the card fades off the real one to blend the two glasses: the tab
        // bar draws its glass a little sharper than a standalone one.
        // Not before the height is final and the dip is within a fraction of
        // a pixel: the rims would jump.
        after(0.58, in: .collapsing) {
            // The real content comes back while its container is still all
            // but clear, so it has rendered by the time the container shows.
            // The app learns the player closed now too: it rebuilds the mini
            // player's content, which showed an empty glass for a frame when
            // that happened at the swap.
            NowPlayingMorph.shared.setCovers(false, animated: false)
            self.onClosing?()
            // A still of the card goes over everything first: whatever the
            // two glasses need to draw themselves happens under it.
            self.addHandOverStill()
            self.after(2.0 / 60.0, in: .collapsing) {
                // Under the still: its glass has these frames to frost.
                NowPlayingMorph.shared.showAccessory()
                // On screen before the swap, not with it.
                self.bridgeVideo()
                self.after(2.0 / 60.0, in: .collapsing) { self.finishCollapse() }
            }
        }
    }

    private var handOverStill: UIView?
    /// Above the card's window, for the still alone.
    private var stillWindow: UIWindow?

    /// A still of the card where the mini player is, over both windows.
    private func addHandOverStill() {
        removeHandOverStill()
        guard let overlayWindow, let scene = overlayWindow.windowScene else { return }
        let screen = scene.screen
        let window = stillWindow ?? UIWindow(windowScene: scene)
        window.isUserInteractionEnabled = false
        window.backgroundColor = .clear
        window.windowLevel = overlayWindow.windowLevel + 1
        window.frame = overlayWindow.frame
        stillWindow = window
        let still = screen.snapshotView(afterScreenUpdates: false)
        // A little larger than the mini player: the dip's last fraction of a
        // point is still under way, and cut to the final frame the still lost
        // the glass's bottom rim, which blinked.
        let frame = glassView.frame
        let margin: CGFloat = 2
        let seen = frame.insetBy(dx: -margin, dy: -margin)
        let holder = UIView(frame: view.convert(seen, to: nil))
        holder.isUserInteractionEnabled = false
        holder.clipsToBounds = true
        holder.layer.cornerCurve = .continuous
        holder.layer.cornerRadius = seen.height / 2
        still.frame = CGRect(origin: CGPoint(x: -holder.frame.minX, y: -holder.frame.minY), size: screen.bounds.size)
        holder.addSubview(still)
        // The flying cover isn't in the screen's still: a copy of it stays
        // on, or the card showed without its cover for a frame.
        // (Not a see-through one, the placeholder: twice, it brightened.)
        let opaque: [CGImageAlphaInfo] = [.none, .noneSkipFirst, .noneSkipLast]
        if !heroContainer.isHidden, heroVideo != nil {
            // The music video plays on: a hole in the still where it lands.
            let hole = heroRig.convert(heroContainer.frame, to: view).offsetBy(dx: margin - frame.minX, dy: margin - frame.minY)
            let path = UIBezierPath(rect: holder.bounds)
            path.append(UIBezierPath(roundedRect: hole, cornerRadius: heroView.layer.cornerRadius))
            let mask = CAShapeLayer()
            mask.path = path.cgPath
            mask.fillRule = .evenOdd
            holder.layer.mask = mask
        } else if !heroContainer.isHidden, let image = heroView.image, let alpha = image.cgImage?.alphaInfo, opaque.contains(alpha) {
            let cover = UIImageView(image: image)
            cover.contentMode = .scaleAspectFill
            cover.clipsToBounds = true
            cover.layer.cornerCurve = .continuous
            cover.layer.cornerRadius = heroView.layer.cornerRadius
            cover.frame = heroRig.convert(heroContainer.frame, to: view).offsetBy(dx: margin - frame.minX, dy: margin - frame.minY)
            holder.addSubview(cover)
        }
        window.addSubview(holder)
        window.isHidden = false
        handOverStill = holder
    }

    /// The still fades off the real mini player.
    private func fadeHandOverStill() {
        guard let holder = handOverStill else { return }
        // A beat late: the real one's first frames stay covered. Quick:
        // over the live glass, a still that stays on reads as more opaque.
        UIView.animate(withDuration: 0.22, delay: 3.0 / 60.0, options: [.curveEaseInOut, .allowUserInteraction]) {
            holder.alpha = 0
        } completion: { _ in
            if self.handOverStill === holder { self.removeHandOverStill() }
        }
    }

    private func removeHandOverStill() {
        handOverStill?.removeFromSuperview()
        handOverStill = nil
        // Let go: hidden, it stayed upright as the phone turned, and its
        // insets were taken for the screen's.
        stillWindow?.isHidden = true
        stillWindow = nil
    }

    /// The music video changes window as the card goes: now and then the
    /// two windows' updates missed each other by a frame, an empty place.
    /// What's on screen right then covers it for a few frames.
    private func bridgeVideo() {
        guard heroVideo != nil, !heroContainer.isHidden, let window = stillWindow, !window.isHidden,
              let scene = window.windowScene else { return }
        let place = heroRig.convert(heroContainer.frame, to: nil)
        let holder = UIView(frame: place)
        holder.clipsToBounds = true
        holder.isUserInteractionEnabled = false
        holder.layer.cornerCurve = .continuous
        holder.layer.cornerRadius = heroView.layer.cornerRadius
        let still = scene.screen.snapshotView(afterScreenUpdates: false)
        still.frame = CGRect(origin: CGPoint(x: -place.minX, y: -place.minY), size: scene.screen.bounds.size)
        holder.addSubview(still)
        window.addSubview(holder)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0 / 60) { holder.removeFromSuperview() }
    }

    private func finishCollapse() {
        stopAnimations()
        fadeHandOverStill()
        finishHero()
        phase = .hidden
        NowPlayingMorph.shared.setCovers(false, animated: false)
        // One transaction: the real mini player and the card swap in the
        // same frame, never both or neither on screen.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        NowPlayingMorph.shared.showAccessory()
        overlayWindow?.isHidden = true
        CATransaction.commit()
        dragOffset = 0
        // The card resets once its window is off screen.
        DispatchQueue.main.async {
            guard self.phase == .hidden else { return }
            self.restFullScreen()
        }
    }

    // MARK: Interactive dismissal

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view).y
        switch gesture.state {
        case .began:
            if phase == .expanding {
                // Grabbed while opening: finish the fades, keep the card where it is.
                stopAnimations()
                finishHero()
                hosting.view.alpha = 1
                backgroundView.alpha = 1
                miniHosting.view.alpha = 0
                miniOverlay.view.alpha = 0
                dimView.alpha = Self.dimming
                glassView.isHidden = true
            } else {
                stopAnimations()
            }
            phase = .dragging
            dragSlop = max(translation, 0)
            // The glass the card turns into once let go, ready under it but
            // unseen: shown only as the finger lifted, it held the closing's
            // first frame (its layout, its traits).
            if glassView.isHidden { prepareMiniLayer(alpha: miniHosting.view.alpha, glassAlpha: 0.02) }
            // The card owns the drag from now on: a slow drag is rarely
            // straight, and the cover pager or the lyrics would otherwise
            // start sliding along with it.
            cancelScrollViews(in: hosting.view)
        case .changed:
            // The drag is only recognized once the finger has gone a few
            // points: the card catches up over the next ones instead of
            // jumping under it on the first frame. Then it follows the
            // finger; pulling up only stretches a little.
            let lag = dragSlop * max(0, 1 - max(translation - dragSlop, 0) / 60)
            let offset = translation - lag
            dragOffset = offset >= 0 ? offset : -pow(-offset, 0.7)
            cardView.transform = CGAffineTransform(translationX: 0, y: dragOffset)
            cardView.layer.cornerRadius = displayCornerRadius * min(max(dragOffset / 80, 0), 1)
            dimView.alpha = Self.dimming * (1 - min(max(dragOffset / max(screenBounds.height, 1), 0), 1))
        case .ended, .cancelled, .failed:
            let velocity = gesture.velocity(in: view).y
            // Like Music: where the card would coast to decides, not just where it is.
            let projected = dragOffset + velocity * 0.18
            if gesture.state == .ended, dragOffset > 10, projected > screenBounds.height * 0.25 {
                collapse(velocity: velocity)
            } else {
                let animator = spring(duration: 0.34, bounce: 0.1, velocity: -velocity / max(abs(dragOffset), 1))
                let full = screenBounds
                animator.addAnimations {
                    self.cardView.transform = .identity
                    self.layoutCard(full)
                    self.cardView.layer.cornerRadius = 0
                    self.dimView.alpha = Self.dimming
                }
                animator.addCompletion { _ in
                    if self.phase == .dragging { self.phase = .shown }
                }
                dragOffset = 0
                glassView.isHidden = true
                glassView.alpha = 1
                run(animator)
            }
        default:
            break
        }
    }

    private func cancelScrollViews(in root: UIView) {
        // Walked by index: removing each view from the front moved the
        // whole rest of the list (the lyrics alone hold hundreds).
        var queue = [root]
        var next = 0
        while next < queue.count {
            let view = queue[next]
            next += 1
            if let scrollView = view as? UIScrollView {
                scrollView.panGestureRecognizer.isEnabled = false
                scrollView.panGestureRecognizer.isEnabled = true
                // A pager left between pages snaps back to its page.
                if scrollView.isPagingEnabled, scrollView.bounds.width > 0 {
                    let page = (scrollView.contentOffset.x / scrollView.bounds.width).rounded()
                    scrollView.setContentOffset(CGPoint(x: page * scrollView.bounds.width, y: scrollView.contentOffset.y), animated: true)
                }
            }
            queue.append(contentsOf: view.subviews)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard phase == .shown || phase == .dragging || phase == .expanding, presentedViewController == nil else { return false }
        return findScrollView(from: touch.view)
    }

    /// Notes the scrollable content under the finger (or pointer); false
    /// over a slider, which keeps its own drags.
    private func findScrollView(from hitView: UIView?) -> Bool {
        scrollViewUnderTouch = nil
        var view = hitView
        while let current = view, current !== self.view {
            if current is UISlider { return false }
            if let scrollView = current as? UIScrollView, scrollViewUnderTouch == nil,
               scrollView.contentSize.height > scrollView.bounds.height + 1
                || (scrollView as? PlayerPullDownClaiming)?.claimsPullDown == true {
                scrollViewUnderTouch = scrollView
            }
            view = current.superview
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan === self.pan || pan === scrollPan else { return true }
        if pan === scrollPan {
            // Scrolls carry no touch: check the card and what's under the pointer here.
            guard phase == .shown || phase == .dragging || phase == .expanding, presentedViewController == nil,
                  findScrollView(from: view.hitTest(pan.location(in: view), with: nil)) else { return false }
        }
        let velocity = pan.velocity(in: view)
        guard velocity.y > 0, velocity.y > abs(velocity.x) * 1.2 else { return false }
        if let scrollView = scrollViewUnderTouch,
           scrollView.contentOffset.y > -scrollView.adjustedContentInset.top + 1
            || (scrollView as? PlayerPullDownClaiming)?.claimsPullDown == true {
            return false
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other.view is UIScrollView && other.view === scrollViewUnderTouch
    }
}

/// A list with something out of sight above its resting place (Up Next's
/// history): pulling it down brings that in instead of closing the player.
@MainActor
protocol PlayerPullDownClaiming: AnyObject {
    var claimsPullDown: Bool { get }
}

/// Holds the screen at 120 Hz while something moves. On ProMotion iPhones
/// nothing else asks for it: the springs, and above all the drag following
/// the finger, could run at 60 Hz where Music's run at 120.
@MainActor
final class FrameRateBoost {
    nonisolated(unsafe) private var link: CADisplayLink?

    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            link?.invalidate()
            link = nil
            guard isActive else { return }
            let link = CADisplayLink(target: Tick(), selector: #selector(Tick.tick))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    deinit { link?.invalidate() }

    private final class Tick: NSObject {
        @objc func tick() {}
    }
}
