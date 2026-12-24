import SwiftUI

/// The songs after the current one. Songs can be queued twice, so a row's
/// identity is its place in the queue.
struct QueueItem: Identifiable {
    let index: Int
    let song: Song
    var id: String { "\(index)-\(song.id.uuidString)" }

    @MainActor static func upcoming(in playerVM: PlayerViewModel) -> [QueueItem] {
        let start = playerVM.currentIndex + 1
        guard playerVM.queue.indices.contains(start) else { return [] }
        return playerVM.queue[start...].enumerated().map { QueueItem(index: start + $0.offset, song: $0.element) }
    }

    /// "12 songs · 43 min"; nothing for an empty queue, which says so.
    static func summary(_ items: [QueueItem]) -> String? {
        summary(of: items.map(\.song))
    }

    static func summary(of songs: [Song]) -> String? {
        guard !songs.isEmpty else { return nil }
        return String(localized: "\(songs.count) songs · \(ListDuration.text(of: songs))")
    }
}

/// "Playing Next" on the Mac: a sheet with the song playing, shuffle and
/// repeat, then the upcoming songs, which can be reordered (long press and
/// drag) or removed (swipe). On iPhone and iPad it's a page of the player
/// (see `PlayerQueuePanel`).
struct PlayerQueueSheet: View {
    @ObservedObject var playerVM: PlayerViewModel

    var body: some View {
        let upcoming = QueueItem.upcoming(in: playerVM)
        NavigationStack {
            List {
                if let current = playerVM.currentSong {
                    Section {
                        HStack(spacing: 12) {
                            ArtworkImage(source: current.artworkSource, cornerRadius: 6, points: 52)
                                .frame(width: 52, height: 52)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(current.title.titleDisplay)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(current.artist.artistDisplay)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "waveform")
                                .symbolEffect(.variableColor.iterative, isActive: playerVM.isPlaying)
                                .foregroundStyle(playerVM.currentSong?.coverMenuTint ?? .white)
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }

                Section {
                    // The list's own side margins, like the songs and headers, so the
                    // capsules line up with everything else. Even space above and
                    // below: the section header below brings its own top padding.
                    QueueModeButtons(playerVM: playerVM)
                        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 0, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .listSectionSeparator(.hidden)
                .listSectionSpacing(0)

                Section {
                    QueueRows(playerVM: playerVM, items: upcoming)
                } header: {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Playing Next")
                            .font(.title3.bold())
                            .foregroundStyle(.primary)
                        Spacer()
                        if let summary = QueueItem.summary(upcoming) {
                            Text(summary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .textCase(nil)
                } footer: {
                    if upcoming.isEmpty {
                        QueueEmptyNote(repeats: playerVM.repeatMode == .all)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .navigationTitle("Up Next")
            .navigationBarTitleDisplayMode(.inline)
            .animation(.snappy(duration: 0.3), value: playerVM.currentIndex)
        }
    }
}

/// What the player's page under the small header shows: the lyrics or Up
/// Next. Its own view, so switching from one to the other cross-fades
/// without the page being rebuilt.
struct PlayerPanelContent: View {
    @ObservedObject var playerVM: PlayerViewModel
    /// The lyrics are built once the player's first opening has settled.
    let lyricsReady: Bool
    /// The lines and rows' side margins, lined up with the header's.
    var queueInset: CGFloat = 24
    /// Room above the capsules (landscape: below the grabber).
    var queueTop: CGFloat = 6
    /// Sideways the lyrics reach past their column, to the slider's ends.
    var lyricsSpread: CGFloat = 0

    /// Up Next is built ahead, once the page has settled, and kept: built at
    /// the tap, it took the slide's first frames.
    @State private var queueReady = false

    var body: some View {
        let showsQueue = playerVM.panel == .queue
        let switches = playerVM.panelCrossFades
        ZStack {
            Group {
                if lyricsReady || playerVM.showLyrics {
                    LyricsView(playerVM: playerVM, spread: lyricsSpread)
                } else {
                    Color.clear
                }
            }
            .padding(.horizontal, -lyricsSpread)
            .modifier(PanelPage(isShown: !showsQueue, side: -1, animates: switches))

            if queueReady || showsQueue {
                PlayerQueuePanel(playerVM: playerVM, inset: queueInset, top: queueTop)
                    .modifier(PanelPage(isShown: showsQueue, side: 1, animates: switches))
                    .transition(.identity)
            }
        }
        .task(id: lyricsReady) {
            guard lyricsReady, !queueReady else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            queueReady = true
        }
    }
}

/// One of the player's two pages. From one to the other they slide a little
/// sideways, the way their buttons sit: lyrics on the left, Up Next on the
/// right.
private struct PanelPage: ViewModifier {
    let isShown: Bool
    /// The side it leaves by: -1 left, 1 right.
    let side: CGFloat
    let animates: Bool

    func body(content: Content) -> some View {
        content
            .offset(x: isShown ? 0 : side * 56)
            .animation(animates ? .spring(duration: 0.5, bounce: 0) : nil, value: isShown)
            // The page leaving is mostly gone before the other shows: two
            // texts fading through each other were a blur of both.
            .opacity(isShown ? 1 : 0)
            .animation(animates ? (isShown ? .easeInOut(duration: 0.3).delay(0.06) : .easeOut(duration: 0.18)) : nil, value: isShown)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
    }
}

/// Up Next in the player, where the lyrics go (as in Music). See
/// `PlayerQueueListView`.
struct PlayerQueuePanel: View {
    @ObservedObject var playerVM: PlayerViewModel
    let inset: CGFloat
    var top: CGFloat = 6
    /// Set where it's shown by something else than the player's page.
    var isShown: Bool?
    /// Off where a side swipe already means something else.
    var swipesToDelete = true

    var body: some View {
        PlayerQueueList(
            playerVM: playerVM,
            queue: playerVM.queue,
            currentIndex: playerVM.currentIndex,
            repeats: playerVM.repeatMode == .all,
            shown: isShown ?? playerVM.showsQueue,
            inset: inset,
            top: top,
            swipesToDelete: swipesToDelete
        )
    }
}

private struct PlayerQueueList: UIViewRepresentable {
    let playerVM: PlayerViewModel
    let queue: [Song]
    let currentIndex: Int
    let repeats: Bool
    let shown: Bool
    let inset: CGFloat
    let top: CGFloat
    let swipesToDelete: Bool

    func makeUIView(context: Context) -> PlayerQueueListView {
        // Built while the phone turns (each layout has its own list), its
        // table's default dark background faded out over the turn.
        var view: PlayerQueueListView!
        UIView.performWithoutAnimation { view = PlayerQueueListView(playerVM: playerVM, inset: inset, top: top) }
        return view
    }

    func updateUIView(_ view: PlayerQueueListView, context: Context) {
        view.swipesToDelete = swipesToDelete
        view.setMargins(inset: inset, top: top)
        view.update(queue: queue, currentIndex: currentIndex, repeats: repeats)
        view.setShown(shown)
    }
}

/// The upcoming songs (Mac sheet): a tap plays one, a long press drags it
/// elsewhere, a swipe takes it out.
private struct QueueRows: View {
    @ObservedObject var playerVM: PlayerViewModel
    let items: [QueueItem]

    var body: some View {
        ForEach(items) { item in
            Button {
                playerVM.playQueueItem(at: item.index)
            } label: {
                SongRow(song: item.song, highlightsCurrent: false, showsLyricsBadge: false)
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
        .onMove { source, destination in
            guard let from = source.first else { return }
            let offset = playerVM.currentIndex + 1
            playerVM.moveQueueItem(from: from + offset, to: destination + offset)
        }
        .onDelete { offsets in
            let offset = playerVM.currentIndex + 1
            for index in offsets.sorted(by: >) {
                playerVM.removeFromQueue(at: index + offset)
            }
        }
    }
}

// MARK: - Up Next in the player

/// Up Next in the player: Shuffle, Repeat and AutoMix, then the songs
/// coming. The songs already played wait above, out of sight: pulling the
/// list down far enough (a tap of the Taptic Engine says when) lets them in,
/// as in Music, with the capsules still between them and the songs coming.
/// Once the list is back below them, they hide again.
///
/// UIKit, for what SwiftUI's lists can't do: a resting place partway down
/// the content, with the rubber band of the top above it. A tap plays a
/// song, a long press drags an upcoming one elsewhere, a swipe takes it out.
final class PlayerQueueListView: UIView, UITableViewDataSource, UITableViewDelegate,
    UITableViewDragDelegate, UITableViewDropDelegate {

    private enum Section: Int, CaseIterable {
        case history, controls, header, upcoming, empty
    }

    var swipesToDelete = true
    /// A song was just picked here: the list follows it, up to what's next.
    private var pickedAt = Date.distantPast

    private let playerVM: PlayerViewModel
    private let table = QueueTableView(frame: .zero, style: .plain)
    private let fade = CAGradientLayer()
    private var inset: CGFloat
    private var top: CGFloat

    private var history: [Song] = []
    private var upcoming: [Song] = []
    private var currentIndex = 0
    private var repeats = false
    private var loaded = false
    private var restsOnLayout = true

    /// The songs played stay above the resting place until a pull lets them in.
    private var historyLocked = true {
        didSet { refreshClaim() }
    }
    /// The pull went far enough to let them in.
    private var pullArmed = false
    /// How far the finger had to go to reach the resting place: the list
    /// follows it one for one until there.
    private var dragStartGap: CGFloat = 0
    /// Flung back down from the songs played: gliding to the capsules,
    /// and whether its tap has come yet.
    private var glidingHome = false
    private var homeTapped = false
    private let haptics = UIImpactFeedbackGenerator(style: .medium)

    /// How far the finger goes past the resting place to let the songs
    /// played in: the finger's way, the same whatever the list's height.
    private static let pullThreshold: CGFloat = 170
    /// How close to the capsules a glide back taps.
    private static let arrivalLead: CGFloat = 4
    private static let topFade: CGFloat = 14
    private static let bottomFade: CGFloat = 36
    /// Room between the last song played and the capsules.
    private static let historyGap: CGFloat = 14

    init(playerVM: PlayerViewModel, inset: CGFloat, top: CGFloat) {
        self.playerVM = playerVM
        self.inset = inset
        self.top = top
        super.init(frame: .zero)

        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.overrideUserInterfaceStyle = .dark
        table.contentInsetAdjustmentBehavior = .never
        table.estimatedRowHeight = 0
        table.estimatedSectionHeaderHeight = 0
        table.estimatedSectionFooterHeight = 0
        table.sectionHeaderHeight = 0
        table.sectionFooterHeight = 0
        table.sectionHeaderTopPadding = 0
        table.scrollsToTop = false
        table.contentInset.bottom = Self.bottomFade
        table.alwaysBounceVertical = true
        table.dataSource = self
        table.delegate = self
        table.dragDelegate = self
        table.dropDelegate = self
        table.dragInteractionEnabled = true
        table.register(QueueSongCell.self, forCellReuseIdentifier: QueueSongCell.reuseID)
        table.register(UITableViewCell.self, forCellReuseIdentifier: Self.hostedID)
        addSubview(table)

        fade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        layer.mask = fade

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: PlayerQueueListView, _) in
            self.reloadKeepingPlace()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Built while the phone turns (each orientation has its own list):
        // the list takes its size and resting place at once, rather than
        // growing out of a corner and scrolling in from its top.
        guard table.bounds.isEmpty || restsOnLayout else {
            table.frame = bounds
            updateFade()
            return
        }
        UIView.performWithoutAnimation {
            table.frame = bounds
            if restsOnLayout, bounds.height > 0 {
                restsOnLayout = false
                table.layoutIfNeeded()
                applyLock()
                table.contentOffset.y = -table.contentInset.top
            }
        }
        updateFade()
    }

    // MARK: Updates

    private var shown = true

    /// Opened again: back to its resting place, the songs played hidden
    /// (it stays as it was while it fades out).
    func setShown(_ shown: Bool) {
        defer { self.shown = shown }
        guard shown, !self.shown, loaded else { return }
        returnToRest()
    }

    private func returnToRest() {
        pullArmed = false
        historyLocked = true
        table.layoutIfNeeded()
        applyLock()
        table.setContentOffset(CGPoint(x: 0, y: -table.contentInset.top), animated: false)
        updateFade()
    }

    func setMargins(inset: CGFloat, top: CGFloat) {
        guard inset != self.inset || top != self.top else { return }
        self.inset = inset
        self.top = top
        reloadKeepingPlace()
    }

    func update(queue: [Song], currentIndex: Int, repeats: Bool) {
        let newHistory = Array(queue.prefix(max(0, min(currentIndex, queue.count))))
        let newUpcoming = queue.indices.contains(currentIndex + 1) ? Array(queue[(currentIndex + 1)...]) : []
        let repeatsChanged = repeats != self.repeats
        self.currentIndex = currentIndex
        self.repeats = repeats

        guard loaded else {
            loaded = true
            history = newHistory
            upcoming = newUpcoming
            historyLocked = true
            restsOnLayout = true
            table.reloadData()
            setNeedsLayout()
            return
        }

        if newHistory == history, newUpcoming == upcoming {
            if repeatsChanged { reconfigure(.empty) }
            return
        }

        if window != nil, Date().timeIntervalSince(pickedAt) < 1.5 {
            pickedAt = .distantPast
            followPick(history: newHistory, upcoming: newUpcoming)
            return
        }

        let historyChanges = newHistory.difference(from: history)
        let upcomingChanges = newUpcoming.difference(from: upcoming)
        // A new queue or a reshuffle: start over without a cascade of rows.
        guard window != nil, historyChanges.count + upcomingChanges.count <= 60 else {
            history = newHistory
            upcoming = newUpcoming
            UIView.transition(with: table, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.reloadKeepingPlace()
            }
            return
        }

        if historyLocked, !historyChanges.isEmpty {
            // Out of sight above: done at once, the songs on screen kept still.
            // Set, not shifted: a new inset already moves a list at its
            // resting place, which shifting again would double.
            UIView.performWithoutAnimation {
                let relative = table.contentOffset.y - anchorY
                table.performBatchUpdates {
                    applyHistory(newHistory, changes: historyChanges, animation: .none)
                }
                applyLock()
                table.contentOffset.y = anchorY + relative
            }
        }
        table.performBatchUpdates {
            if !historyLocked, !historyChanges.isEmpty {
                applyHistory(newHistory, changes: historyChanges, animation: .fade)
            }
            applyUpcoming(newUpcoming, changes: upcomingChanges)
        }
        reconfigure(.header)
        if repeatsChanged { reconfigure(.empty) }
        refreshClaim()
    }

    /// A song picked in the list: back to the resting place, the song after
    /// it gliding from where it was up to the first place, with those below.
    /// Left where it was, the list ended up far down among later songs.
    private func followPick(history newHistory: [Song], upcoming newUpcoming: [Song]) {
        // Where the next song stands now (just below the one picked).
        let skipped = newHistory.count - history.count
        let nextPath = IndexPath(row: skipped, section: Section.upcoming.rawValue)
        let nextWasListed = skipped > 0 && upcoming.indices.contains(skipped)
        let before = nextWasListed ? table.rectForRow(at: nextPath).minY - table.contentOffset.y : nil
        // What's above it leaves as it was, fading.
        var leaving: UIView?
        if let before {
            let above = CGRect(x: 0, y: 0, width: table.bounds.width, height: min(max(before, 0), table.bounds.height))
            if above.height > 1 {
                leaving = resizableSnapshotView(from: above, afterScreenUpdates: false, withCapInsets: .zero)
                leaving?.frame = above
            }
        } else {
            leaving = snapshotView(afterScreenUpdates: false)
        }

        UIView.performWithoutAnimation {
            table.setContentOffset(table.contentOffset, animated: false)
            history = newHistory
            upcoming = newUpcoming
            table.reloadData()
            returnToRest()
            table.layoutIfNeeded()
            refreshClaim()
        }

        let songs = table.visibleCells.filter { table.indexPath(for: $0)?.section == Section.upcoming.rawValue }
        let others = table.visibleCells.filter { !songs.contains($0) }
        let after = table.rectForRow(at: IndexPath(row: 0, section: upcoming.isEmpty ? Section.empty.rawValue : Section.upcoming.rawValue)).minY - table.contentOffset.y
        let way = (before ?? after) - after
        // The capsules and title were already there: they stay put, the
        // songs above the next one leaving under them.
        let titleWasShown = before.map { abs($0 - after - CGFloat(skipped) * songHeight) < 1 } ?? false
        let window = UIView(frame: CGRect(x: 0, y: titleWasShown ? after : 0, width: bounds.width, height: bounds.height))
        window.clipsToBounds = true
        window.isUserInteractionEnabled = false
        if let leaving {
            leaving.frame.origin.y -= window.frame.minY
            window.addSubview(leaving)
            addSubview(window)
        }
        UIView.performWithoutAnimation {
            songs.forEach {
                $0.transform = CGAffineTransform(translationX: 0, y: way)
                if before == nil { $0.alpha = 0 }
            }
            if !titleWasShown { others.forEach { $0.alpha = 0 } }
        }
        UIView.animate(springDuration: 0.55, bounce: 0, options: [.allowUserInteraction]) {
            songs.forEach {
                $0.transform = .identity
                $0.alpha = 1
            }
            // Together, so they never cross.
            leaving?.transform = CGAffineTransform(translationX: 0, y: -way)
        }
        UIView.animate(withDuration: 0.3, delay: 0.16, options: [.curveEaseOut, .allowUserInteraction]) {
            others.forEach { $0.alpha = 1 }
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) {
            leaving?.alpha = 0
        } completion: { _ in
            window.removeFromSuperview()
        }
    }

    /// Over hidden songs played, a pull down is the list's, not the player's.
    private func refreshClaim() {
        table.claimsPullDown = historyLocked && !history.isEmpty
    }

    private func applyHistory(_ new: [Song], changes: CollectionDifference<Song>, animation: UITableView.RowAnimation) {
        let section = Section.history.rawValue
        let old = history
        history = new
        if old.isEmpty || new.isEmpty {
            let rows = old.isEmpty ? new.count + 2 : old.count + 2
            let paths = (0..<rows).map { IndexPath(row: $0, section: section) }
            if old.isEmpty { table.insertRows(at: paths, with: animation) } else { table.deleteRows(at: paths, with: animation) }
            return
        }
        for change in changes {
            switch change {
            case let .remove(offset, _, _): table.deleteRows(at: [IndexPath(row: offset + 1, section: section)], with: animation)
            case let .insert(offset, _, _): table.insertRows(at: [IndexPath(row: offset + 1, section: section)], with: animation)
            }
        }
    }

    private func applyUpcoming(_ new: [Song], changes: CollectionDifference<Song>) {
        let section = Section.upcoming.rawValue
        let wasEmpty = upcoming.isEmpty
        upcoming = new
        for change in changes {
            switch change {
            case let .remove(offset, _, _): table.deleteRows(at: [IndexPath(row: offset, section: section)], with: .fade)
            case let .insert(offset, _, _): table.insertRows(at: [IndexPath(row: offset, section: section)], with: .fade)
            }
        }
        let note = [IndexPath(row: 0, section: Section.empty.rawValue)]
        if wasEmpty, !new.isEmpty { table.deleteRows(at: note, with: .fade) }
        if !wasEmpty, new.isEmpty { table.insertRows(at: note, with: .fade) }
    }

    private func reconfigure(_ section: Section) {
        guard table.numberOfSections > section.rawValue, table.numberOfRows(inSection: section.rawValue) > 0 else { return }
        table.reconfigureRows(at: [IndexPath(row: 0, section: section.rawValue)])
    }

    /// Everything again, the list where it was relative to the capsules.
    private func reloadKeepingPlace() {
        let relative = table.contentOffset.y - anchorY
        table.reloadData()
        table.layoutIfNeeded()
        if relative <= 0 { historyLocked = true }
        applyLock()
        let minY = -table.contentInset.top
        let maxY = max(minY, table.contentSize.height + table.contentInset.bottom - table.bounds.height)
        table.contentOffset.y = min(max(anchorY + relative, minY), maxY)
        refreshClaim()
        updateFade()
    }

    // MARK: The pull

    /// Where the capsules start: the list's resting place.
    private var anchorY: CGFloat {
        table.rect(forSection: Section.controls.rawValue).minY
    }

    private func applyLock() {
        table.contentInset.top = historyLocked ? -anchorY : 0
    }

    /// Fades the top edge once the list has moved from its resting place,
    /// so the capsules sit crisp there.
    private func updateFade() {
        let height = max(bounds.height, 1)
        let moved = min(Self.topFade, abs(table.contentOffset.y + table.contentInset.top))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        fade.locations = [0, NSNumber(value: Double(moved / height)), NSNumber(value: Double(1 - Self.bottomFade / height)), 1]
        CATransaction.commit()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pullArmed = false
        glidingHome = false
        homeTapped = false
        scrollView.decelerationRate = .normal
        dragStartGap = scrollView.contentOffset.y + scrollView.contentInset.top
        if !history.isEmpty { haptics.prepare() }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateFade()
        guard !history.isEmpty, scrollView.isTracking || scrollView.isDecelerating else { return }
        if !historyLocked {
            let gap = anchorY - scrollView.contentOffset.y
            // Gliding in, the tap comes as it looks there, not at the end
            // of its last, barely moving points.
            if glidingHome, !homeTapped, scrollView.isDecelerating, gap <= Self.arrivalLead {
                homeTapped = true
                haptics.impactOccurred()
            }
            // Back down to the songs to come: the songs played hide again,
            // with a tap as it locks in.
            if gap <= 0.5 {
                historyLocked = true
                applyLock()
                // Still held: a pull from here starts counting afresh.
                dragStartGap = scrollView.panGestureRecognizer.translation(in: self).y
                    + scrollView.contentOffset.y + scrollView.contentInset.top
                if !homeTapped { haptics.impactOccurred() }
                homeTapped = false
                updateFade()
            }
            return
        }
        guard scrollView.isTracking else { return }
        let beyond = -scrollView.contentInset.top - scrollView.contentOffset.y
        guard beyond > 0 else {
            pullArmed = false
            return
        }
        let pull = scrollView.panGestureRecognizer.translation(in: self).y - dragStartGap
        if pull >= Self.pullThreshold, !pullArmed {
            pullArmed = true
            haptics.impactOccurred()
        } else if pull < Self.pullThreshold * 0.8, pullArmed {
            pullArmed = false
        }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        if !historyLocked {
            // A fling down from the songs played stops on the songs to come,
            // braking firmly: the usual long coast made it seem to arrive
            // well before it did.
            if scrollView.contentOffset.y < anchorY, targetContentOffset.pointee.y > anchorY {
                targetContentOffset.pointee.y = anchorY
                scrollView.decelerationRate = .fast
                glidingHome = true
                haptics.prepare()
            }
            return
        }
        guard pullArmed else { return }
        pullArmed = false
        historyLocked = false
        applyLock()
        haptics.prepare()
        // Glides on from where it was let go, the songs played now in reach:
        // at least most of the view's worth of them, even let go slowly.
        let rate = scrollView.decelerationRate.rawValue
        let projected = scrollView.contentOffset.y + velocity.y * rate / (1 - rate)
        let reveal = min(anchorY, bounds.height * 0.6)
        targetContentOffset.pointee.y = min(max(projected, 0), anchorY - reveal)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { relockIfPassed() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        relockIfPassed()
        glidingHome = false
        homeTapped = false
        scrollView.decelerationRate = .normal
    }

    /// Back below the songs played: they hide again.
    private func relockIfPassed() {
        guard !historyLocked, table.contentOffset.y >= anchorY - 0.5 else { return }
        historyLocked = true
        applyLock()
        updateFade()
    }

    // MARK: Rows

    private static let hostedID = "Hosted"

    private var songHeight: CGFloat {
        let text = UIFont.preferredFont(forTextStyle: .body).lineHeight + UIFont.preferredFont(forTextStyle: .subheadline).lineHeight + 2
        return ceil(max(44, text)) + 12
    }

    private var titleHeight: CGFloat {
        ceil(UIFont.preferredFont(forTextStyle: .title3).lineHeight)
    }

    private var buttonsHeight: CGFloat {
        ceil(UIFont.preferredFont(forTextStyle: .subheadline).lineHeight) + 24
    }

    func numberOfSections(in tableView: UITableView) -> Int { Section.allCases.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section) {
        case .history: history.isEmpty ? 0 : history.count + 2
        case .controls, .header: 1
        case .upcoming: upcoming.count
        case .empty: upcoming.isEmpty ? 1 : 0
        case nil: 0
        }
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        switch Section(rawValue: indexPath.section) {
        case .history:
            if indexPath.row == 0 { return top + titleHeight + 12 }
            return indexPath.row == history.count + 1 ? Self.historyGap : songHeight
        case .controls: return top + buttonsHeight
        case .header: return 20 + titleHeight + 12
        case .upcoming: return songHeight
        case .empty: return ceil(UIFont.preferredFont(forTextStyle: .subheadline).lineHeight) + 8
        case nil: return 0
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        // A new cell starts dark: cleared within the turn's animation, it
        // faded out as a dark block.
        var cell: UITableViewCell!
        UIView.performWithoutAnimation { cell = makeCell(tableView, at: indexPath) }
        return cell
    }

    private func makeCell(_ tableView: UITableView, at indexPath: IndexPath) -> UITableViewCell {
        if let song = song(at: indexPath) {
            let cell = tableView.dequeueReusableCell(withIdentifier: QueueSongCell.reuseID, for: indexPath) as! QueueSongCell
            cell.configure(song: song, inset: inset)
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: Self.hostedID, for: indexPath)
        cell.backgroundConfiguration = .clear()
        cell.selectionStyle = .none
        let inset = inset
        let top = top
        let playerVM = playerVM
        switch Section(rawValue: indexPath.section) {
        case .history:
            cell.contentConfiguration = indexPath.row == 0
                ? UIHostingConfiguration { QueueSectionTitle(title: "History", summary: nil, inset: inset, top: top) }.margins(.all, 0)
                : nil
        case .controls:
            // The full screen video's column.
            let isNarrow = !swipesToDelete
            cell.contentConfiguration = UIHostingConfiguration {
                QueueModeButtons(playerVM: playerVM, isNarrow: isNarrow)
                    .padding(.horizontal, inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
            .margins(.all, 0)
        case .header:
            let summary = QueueItem.summary(of: upcoming)
            cell.contentConfiguration = UIHostingConfiguration {
                QueueSectionTitle(title: "Playing Next", summary: summary, inset: inset, top: 20)
            }
            .margins(.all, 0)
        case .empty:
            let repeats = repeats
            cell.contentConfiguration = UIHostingConfiguration {
                QueueEmptyNote(repeats: repeats)
                    .padding(.horizontal, inset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .margins(.all, 0)
        default:
            cell.contentConfiguration = nil
        }
        return cell
    }

    private func song(at indexPath: IndexPath) -> Song? {
        switch Section(rawValue: indexPath.section) {
        case .history: history.indices.contains(indexPath.row - 1) ? history[indexPath.row - 1] : nil
        case .upcoming: upcoming.indices.contains(indexPath.row) ? upcoming[indexPath.row] : nil
        default: nil
        }
    }

    /// The song's place in the whole queue.
    private func queueIndex(at indexPath: IndexPath) -> Int? {
        guard song(at: indexPath) != nil else { return nil }
        return indexPath.section == Section.history.rawValue ? indexPath.row - 1 : currentIndex + 1 + indexPath.row
    }

    func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        song(at: indexPath) != nil
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let index = queueIndex(at: indexPath) else { return }
        pickedAt = Date()
        playerVM.playQueueItem(at: index)
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard swipesToDelete else { return UISwipeActionsConfiguration(actions: []) }
        guard indexPath.section == Section.upcoming.rawValue, let song = song(at: indexPath) else { return nil }
        let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
            guard let self, let row = self.upcoming.firstIndex(where: { $0.id == song.id }) else { return done(false) }
            let index = self.currentIndex + 1 + row
            self.table.performBatchUpdates {
                self.upcoming.remove(at: row)
                self.table.deleteRows(at: [IndexPath(row: row, section: Section.upcoming.rawValue)], with: .automatic)
                if self.upcoming.isEmpty {
                    self.table.insertRows(at: [IndexPath(row: 0, section: Section.empty.rawValue)], with: .fade)
                }
            }
            self.reconfigure(.header)
            self.playerVM.removeFromQueue(at: index)
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [delete])
    }

    // MARK: Reordering

    func tableView(_ tableView: UITableView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
        guard indexPath.section == Section.upcoming.rawValue, let song = song(at: indexPath) else { return [] }
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = song.id
        return [item]
    }

    func tableView(_ tableView: UITableView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool { true }

    func tableView(_ tableView: UITableView, dragPreviewParametersForRowAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        previewParameters(at: indexPath)
    }

    func tableView(_ tableView: UITableView, dropPreviewParametersForRowAt indexPath: IndexPath) -> UIDragPreviewParameters? {
        previewParameters(at: indexPath)
    }

    private func previewParameters(at indexPath: IndexPath) -> UIDragPreviewParameters? {
        guard let cell = table.cellForRow(at: indexPath) else { return nil }
        let parameters = UIDragPreviewParameters()
        let rect = cell.bounds.insetBy(dx: max(0, inset - 10), dy: 0)
        parameters.visiblePath = UIBezierPath(roundedRect: rect, cornerRadius: 12)
        parameters.backgroundColor = UIColor(white: 0.17, alpha: 1)
        return parameters
    }

    func tableView(_ tableView: UITableView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?) -> UITableViewDropProposal {
        guard session.localDragSession != nil, let destinationIndexPath,
              destinationIndexPath.section == Section.upcoming.rawValue else {
            return UITableViewDropProposal(operation: .forbidden)
        }
        return UITableViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
    }

    /// Moves go through `moveRowAt`.
    func tableView(_ tableView: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {}

    func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        indexPath.section == Section.upcoming.rawValue
    }

    func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt source: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        let section = Section.upcoming.rawValue
        if proposed.section < section { return IndexPath(row: 0, section: section) }
        if proposed.section > section { return IndexPath(row: max(upcoming.count - 1, 0), section: section) }
        return proposed
    }

    func tableView(_ tableView: UITableView, moveRowAt source: IndexPath, to destination: IndexPath) {
        let section = Section.upcoming.rawValue
        guard source.section == section, destination.section == section,
              upcoming.indices.contains(source.row), source.row != destination.row else { return }
        let song = upcoming.remove(at: source.row)
        upcoming.insert(song, at: min(destination.row, upcoming.count))
        let offset = currentIndex + 1
        playerVM.moveQueueItem(from: offset + source.row,
                               to: offset + (destination.row > source.row ? destination.row + 1 : destination.row))
    }
}

/// The list itself: says when a pull down is its own (see `PlayerPullDownClaiming`).
private final class QueueTableView: UITableView, PlayerPullDownClaiming {
    var claimsPullDown = false
}

/// A song of Up Next: artwork, title, artist.
private final class QueueSongCell: UITableViewCell {
    static let reuseID = "QueueSongCell"

    private let artworkView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let highlight = UIView()
    private let artworkLoader = ArtworkImageLoader()
    private var leading: NSLayoutConstraint!
    private var trailing: NSLayoutConstraint!
    private var inset: CGFloat = 24
    private static let placeholder = UIImage(systemName: "music.note")

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        adoptsRowHover()
        // A rounded veil under the finger, inside the margins.
        let selected = UIView()
        highlight.backgroundColor = UIColor.white.withAlphaComponent(0.1)
        highlight.layer.cornerRadius = 10
        highlight.layer.cornerCurve = .continuous
        selected.addSubview(highlight)
        selectedBackgroundView = selected

        artworkView.contentMode = .scaleAspectFill
        artworkView.clipsToBounds = true
        artworkView.layer.cornerRadius = 5
        artworkView.layer.cornerCurve = .continuous
        artworkView.backgroundColor = .tertiarySystemFill
        artworkView.tintColor = .tertiaryLabel
        artworkView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        artworkView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel

        let text = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        text.axis = .vertical
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(artworkView)
        contentView.addSubview(text)
        leading = artworkView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: inset)
        trailing = text.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -inset)
        NSLayoutConstraint.activate([
            leading, trailing,
            artworkView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            artworkView.widthAnchor.constraint(equalToConstant: 44),
            artworkView.heightAnchor.constraint(equalToConstant: 44),
            text.leadingAnchor.constraint(equalTo: artworkView.trailingAnchor, constant: 12),
            text.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func prepareForReuse() {
        super.prepareForReuse()
        artworkLoader.cancel()
        artworkView.image = nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight.frame = (selectedBackgroundView?.bounds ?? bounds).insetBy(dx: max(0, inset - 10), dy: 0)
    }

    func configure(song: Song, inset: CGFloat) {
        self.inset = inset
        leading.constant = inset
        trailing.constant = -inset
        artworkLoader.load(song.artworkSource, into: artworkView, points: 44, placeholder: Self.placeholder)
        titleLabel.text = song.title.titleDisplay
        subtitleLabel.text = song.artist.artistDisplay
        accessibilityLabel = "\(song.title.titleDisplay), \(song.artist.artistDisplay)"
        setNeedsLayout()
    }
}

/// "History" and "Playing Next", with the songs' count and length.
private struct QueueSectionTitle: View {
    let title: LocalizedStringKey
    let summary: String?
    let inset: CGFloat
    let top: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.title3.bold())
                .foregroundStyle(.white)
            Spacer()
            if let summary {
                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .lineLimit(1)
        .padding(.horizontal, inset)
        .padding(.top, top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct QueueEmptyNote: View {
    let repeats: Bool

    var body: some View {
        Text(repeats ? "The queue will start over." : "Nothing else is queued.")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }
}

/// Shuffle, repeat and AutoMix, as capsules lit in the cover's color.
private struct QueueModeButtons: View {
    @ObservedObject var playerVM: PlayerViewModel
    var isNarrow = false
    @AppStorage(MusicPlayerService.autoMixKey) private var autoMix = false
    @AppTintSelection private var appTint

    var body: some View {
        let tint = playerVM.currentSong?.coverTint ?? appTint.color
        HStack(spacing: isNarrow ? 8 : 12) {
            Button {
                playerVM.toggleShuffle()
            } label: {
                QueueToggleLabel(title: "Shuffle", systemImage: "shuffle", isNarrow: isNarrow)
            }
            .buttonStyle(QueueToggleStyle(isOn: playerVM.shuffleMode == .on, tint: tint))

            Button {
                playerVM.toggleRepeat()
            } label: {
                QueueToggleLabel(title: repeatTitle, systemImage: playerVM.repeatMode == .one ? "repeat.1" : "repeat", isNarrow: isNarrow)
            }
            .buttonStyle(QueueToggleStyle(isOn: playerVM.repeatMode != .off, tint: tint))

            Button {
                autoMix.toggle()
            } label: {
                QueueToggleLabel(title: "AutoMix", systemImage: "circlebadge.2.fill", isNarrow: isNarrow)
            }
            .buttonStyle(QueueToggleStyle(isOn: autoMix, tint: tint))
        }
        .font((isNarrow ? Font.footnote : .subheadline).weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    private var repeatTitle: LocalizedStringKey {
        switch playerVM.repeatMode {
        case .off, .all: "Repeat"
        case .one: "Repeat One"
        }
    }
}

/// Icon and title side by side, centred in the capsule (a `Label` in a
/// table cell takes the list's layout and pushes them apart).
private struct QueueToggleLabel: View {
    let title: LocalizedStringKey
    let systemImage: String
    var isNarrow = false

    var body: some View {
        HStack(spacing: isNarrow ? 4 : 6) {
            Image(systemName: systemImage)
                .contentTransition(.symbolEffect(.replace))
            Text(title)
        }
        .padding(.horizontal, isNarrow ? 6 : 10)
        .frame(maxWidth: .infinity)
    }
}

private struct QueueToggleStyle: ButtonStyle {
    let isOn: Bool
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isOn ? Color.white : Color.primary)
            .padding(.vertical, 11)
            .background {
                Capsule().fill(isOn ? tint.opacity(0.62) : .clear)
            }
            .glassEffect(.regular.interactive(), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
            .animation(.snappy(duration: 0.25), value: isOn)
    }
}

extension Song {
    /// The cover's color, deep enough for white labels (queue toggles).
    var coverTint: Color? {
        guard let first = playerArtworkColors.first else { return nil }
        var hue = CGFloat(0), saturation = CGFloat(0), brightness = CGFloat(0), alpha = CGFloat(0)
        UIColor(first).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        return Color(hue: hue, saturation: saturation < 0.12 ? saturation : max(saturation, 0.45), brightness: min(max(brightness, 0.42), 0.68))
    }

    /// The pages' glow, in the accent's hue (none for a grey cover: a grey
    /// wash only dulled the page).
    var coverGlowTint: Color? {
        Color.glow(from: Self.accentUIColor(for: artworkSource))
    }

    /// The one color the app takes from a cover, for the pages' glow and the
    /// Infused accent alike: the player's main color when it has one; for a
    /// mostly grey photo, the album page's color, which finds its touch of
    /// color. Grey when there's none (or no artwork).
    static func accentUIColor(for source: ArtworkSource?) -> UIColor {
        guard let source else { return .gray }
        let player = playerArtworkUIColors(for: source)
        if player != fallbackArtworkUIColors, let first = player.first {
            var hue = CGFloat(0), saturation = CGFloat(0), brightness = CGFloat(0), alpha = CGFloat(0)
            first.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            if saturation >= 0.12 { return first }
        }
        // Black without artwork.
        return albumBackgroundUIColor(for: source)
    }

    /// The same hue for icons on a menu's dark glass: lighter, and never
    /// neon, so it reads beside white text. Grey covers stay soft white.
    var coverMenuTint: Color? {
        playerArtworkColors.first.map { Color.menuTint(from: UIColor($0)) }
    }

    /// The cover's colour for system sheets, which can be light or dark:
    /// deeper on light backgrounds, lighter on dark ones.
    var coverSheetTint: UIColor {
        playerArtworkColors.first.map { UIColor.contentTint(from: UIColor($0)) } ?? .label
    }
}

extension UIColor {
    /// A cover or page colour as a tint for text and icons: pale on dark
    /// backgrounds, deeper on light ones. Grey gives the label colour.
    static func contentTint(from color: UIColor) -> UIColor {
        var hue = CGFloat(0), saturation = CGFloat(0), brightness = CGFloat(0), alpha = CGFloat(0)
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        guard saturation >= 0.12 else { return .label }
        return UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(hue: hue, saturation: min(max(saturation, 0.12), 0.22), brightness: 1, alpha: 1)
                : UIColor(hue: hue, saturation: min(max(saturation, 0.55), 0.8), brightness: 0.55, alpha: 1)
        }
    }
}

extension Color {
    /// A pale version of a cover or page colour for menu icons on dark
    /// glass: readable beside white text. Grey stays soft white.
    static func menuTint(from color: UIColor) -> Color {
        var hue = CGFloat(0), saturation = CGFloat(0), brightness = CGFloat(0), alpha = CGFloat(0)
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        guard saturation >= 0.12 else { return Color(white: 0.88) }
        return Color(hue: hue, saturation: min(max(saturation, 0.12), 0.22), brightness: 1)
    }
}
