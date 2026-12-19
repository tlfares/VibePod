import SwiftUI
import WidgetKit

@main
struct LRCplayerWidgetBundle: WidgetBundle {
    var body: some Widget {
        NowPlayingWidget()
        ProgramsWidget()
        QuickPlayWidget()
    }
}
