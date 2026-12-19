import Foundation
import WidgetKit

extension TogglePlaybackIntent {
    func runToggle() async {
        let currentlyPlaying = WidgetStateStore.read()?.isPlaying ?? false
        WidgetStateStore.updatePlayback(isPlaying: !currentlyPlaying)
        WidgetCenter.shared.reloadAllTimelines()
    }
}

extension NextTrackIntent {
    func runNext() async {}
}

extension PreviousTrackIntent {
    func runPrevious() async {}
}

// The Programs' buttons run in the app, which alone can play them.

extension ProgramEntityQuery {
    /// The Programs as the app last wrote them.
    func allPrograms() async -> [ProgramEntity] {
        WidgetProgramsStore.read().map(\.entity)
    }
}

extension PlayProgramIntent {
    func runPlay() async throws {}
}

extension PauseProgramIntent {
    func runPause() async {}
}

extension StopProgramIntent {
    func runStop() async {}
}

// Quick Play's albums and playlists play in the app.

extension PlayQuickPlayItemIntent {
    func runPlay() async {}
}
