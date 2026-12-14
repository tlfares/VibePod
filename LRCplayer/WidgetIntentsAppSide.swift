import Foundation

// Each returns once the widget's state is written: the widget reloads when
// its button's intent returns, so it shows the change straight away.

extension TogglePlaybackIntent {
    func runToggle() async {
        await MainActor.run { MusicPlayerService.shared.togglePlayPause() }
        await MusicPlayerService.shared.widgetStateWritten()
    }
}

extension NextTrackIntent {
    func runNext() async {
        await MainActor.run { MusicPlayerService.shared.next() }
        await MusicPlayerService.shared.widgetStateWritten()
    }
}

extension PreviousTrackIntent {
    func runPrevious() async {
        await MainActor.run { MusicPlayerService.shared.skipToPreviousTrack() }
        await MusicPlayerService.shared.widgetStateWritten()
    }
}
