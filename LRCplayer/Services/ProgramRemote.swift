import Combine
import Foundation
import UIKit
import WidgetKit

/// The Programs from outside the app: the widget, Shortcuts and Siri. It
/// keeps the widget's snapshot in step with the Programs and the one playing,
/// and plays, pauses and stops them like their tiles do.
@MainActor
final class ProgramRemote {
    static let shared = ProgramRemote()

    private var cancellables = Set<AnyCancellable>()

    private init() {}

    func start() {
        guard cancellables.isEmpty, WidgetAppGroup.defaults != nil else { return }
        let store = ProgramStore.shared, runner = ProgramRunner.shared
        let changes: [AnyPublisher<Void, Never>] = [
            store.$programs.map { _ in () }.eraseToAnyPublisher(),
            runner.$activeID.map { _ in () }.eraseToAnyPublisher(),
            runner.$currentStep.map { _ in () }.eraseToAnyPublisher(),
            runner.$stepCount.map { _ in () }.eraseToAnyPublisher(),
            runner.$stopsAt.map { _ in () }.eraseToAnyPublisher(),
            runner.$paused.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.writeSnapshot() }
            .store(in: &cancellables)
        // A playlist or song renamed since changes a summary: caught on the
        // way out.
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.writeSnapshot() }
            .store(in: &cancellables)
    }

    /// Writes the Programs as they stand; the widget reloads only if they changed.
    func writeSnapshot() {
        let library = AppModel.shared.libraryVM
        let runner = ProgramRunner.shared
        let programs = ProgramStore.shared.programs.map { program in
            let colors = program.palette.colors
            var item = WidgetProgram(
                id: program.id,
                name: program.name,
                symbol: program.symbol,
                start: [colors.start.red, colors.start.green, colors.start.blue],
                end: [colors.end.red, colors.end.green, colors.end.blue],
                // Its description off: its outline, which counts the sleep timer.
                summary: program.subtitle(in: library),
                stopAfterText: program.summaryVisible ? program.stopAfter.map(ProgramFormat.minutes) : nil
            )
            if runner.activeID == program.id {
                item.state = .playing
                item.statusText = runner.currentStep.map { String(localized: "Step \($0 + 1) of \(runner.stepCount)") }
                item.stopsAt = runner.stopsAt
            } else if let run = runner.paused[program.id] {
                item.state = .paused
                let paused = String(localized: "Paused")
                item.statusText = run.step.map { "\(paused) · " + String(localized: "Step \($0 + 1) of \(run.stepCount)") } ?? paused
            }
            return item
        }
        if WidgetProgramsStore.write(programs) {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetKind.programs)
        }
    }

    /// Resumes a paused Program, or starts it. False when its steps found
    /// no song.
    func play(_ id: UUID) -> Bool {
        guard let program = ProgramStore.shared.program(withID: id) else { return false }
        let runner = ProgramRunner.shared, model = AppModel.shared
        if runner.activeID == id {
            // A widget behind the app: it's already on.
            MusicPlayerService.shared.play()
            return true
        }
        if runner.paused[id] != nil, runner.resume(id, library: model.libraryVM) { return true }
        return runner.run(program, library: model.libraryVM, player: model.playerVM)
    }

    func pause() {
        ProgramRunner.shared.pause()
    }

    /// Playing: the music stops. Paused: its progress goes.
    func stop(_ id: UUID) {
        let runner = ProgramRunner.shared
        if runner.activeID == id {
            runner.end()
            MusicPlayerService.shared.pause()
        }
        runner.forget(id)
    }
}

enum ProgramIntentError: Error, CustomLocalizedStringResourceConvertible {
    case nothingToPlay

    var localizedStringResource: LocalizedStringResource {
        "None of this program’s actions found songs in your library."
    }
}

// MARK: - Intents, app side

// Each returns once the widgets' state is written: a widget reloads when its
// button's intent returns, so it shows the change straight away.

extension ProgramEntityQuery {
    func allPrograms() async -> [ProgramEntity] {
        await MainActor.run {
            ProgramStore.shared.programs.map { ProgramEntity(id: $0.id, name: $0.name, symbol: $0.symbol) }
        }
    }
}

extension PlayProgramIntent {
    func runPlay() async throws {
        let id = program.id
        let played = await MainActor.run {
            let played = ProgramRemote.shared.play(id)
            ProgramRemote.shared.writeSnapshot()
            return played
        }
        guard played else { throw ProgramIntentError.nothingToPlay }
        await MusicPlayerService.shared.widgetStateWritten()
    }
}

extension PauseProgramIntent {
    func runPause() async {
        await MainActor.run {
            ProgramRemote.shared.pause()
            ProgramRemote.shared.writeSnapshot()
        }
        await MusicPlayerService.shared.widgetStateWritten()
    }
}

extension StopProgramIntent {
    func runStop() async {
        let id = program.id
        await MainActor.run {
            ProgramRemote.shared.stop(id)
            ProgramRemote.shared.writeSnapshot()
        }
        await MusicPlayerService.shared.widgetStateWritten()
    }
}
