import SwiftUI

struct LyricsLineBreakRequest: Identifiable {
    let id = UUID()
    /// The file's line (not cut by a mark).
    let line: LyricsLine
}

/// Held line › Line Breaks: the line cut in two, or some of its words given
/// to the line before or after, with the result shown as it will be.
struct LyricsLineBreakSheet: View {
    let playerVM: PlayerViewModel
    let line: LyricsLine

    enum Kind: Hashable { case split, previous, next }

    @Environment(\.dismiss) private var dismiss
    @State private var kind: Kind = .split
    @State private var word = 0

    private var words: [String] {
        LyricWords.ranges(in: line.text).map { String(line.text[$0]) }
    }

    private var lines: [LyricsLine] { playerVM.rawLyrics?.lines ?? [] }
    private var index: Int? { lines.firstIndex { $0.id == line.id } }

    private var kinds: [Kind] {
        guard let index else { return [] }
        var kinds: [Kind] = words.count > 1 ? [.split] : []
        if LyricsLineBreak.neighbour(of: index, by: -1, in: lines) != nil { kinds.append(.previous) }
        if LyricsLineBreak.neighbour(of: index, by: 1, in: lines) != nil { kinds.append(.next) }
        return kinds
    }

    private var edit: LyricsLineBreak {
        switch kind {
        case .split: .split(at: word)
        case .previous: .toPrevious(through: word)
        case .next: .toNext(from: word)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    Picker("Line Breaks", selection: $kind.animation(.smooth(duration: 0.35))) {
                        ForEach(kinds, id: \.self) { kind in
                            switch kind {
                            case .split: Text("Split").tag(kind)
                            case .previous: Text("To Previous").tag(kind)
                            case .next: Text("To Next").tag(kind)
                            }
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    VStack(alignment: .leading, spacing: 14) {
                        Text(instruction)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .contentTransition(.interpolate)
                            .fixedSize(horizontal: false, vertical: true)
                        WordFlow(spacing: 2, lineSpacing: 8) {
                            ForEach(words.indices, id: \.self) { index in
                                chip(index)
                            }
                        }
                    }

                    if !result.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Result")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 14) {
                                ForEach(result.indices, id: \.self) { index in
                                    Text(result[index])
                                        .font(.title3.weight(.bold))
                                        .contentTransition(.interpolate)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .navigationTitle("Line Breaks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", systemImage: "checkmark") {
                        playerVM.breakLyricLine(line, edit)
                        dismiss()
                    }
                    .disabled(result.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            kind = kinds.first ?? .split
            word = defaultWord(for: kind)
        }
        .onChange(of: kind) { _, kind in
            withAnimation(.smooth(duration: 0.3)) { word = defaultWord(for: kind) }
        }
        .sensoryFeedback(.selection, trigger: word)
    }

    private var instruction: LocalizedStringKey {
        switch kind {
        case .split: "Tap the word that starts the second line"
        case .previous: "Tap the last word that belongs to the previous line"
        case .next: "Tap the first word that belongs to the next line"
        }
    }

    private func defaultWord(for kind: Kind) -> Int {
        switch kind {
        case .split: max(1, (words.count + 1) / 2)
        case .previous: 0
        case .next: max(words.count - 1, 0)
        }
    }

    /// The lines this touches, as they'll be.
    private var result: [String] {
        guard let index, let rows = edit.apply(to: index, in: lines, timings: [:]) else { return [] }
        var touched: Set<Int> = [index]
        if kind == .previous, let other = LyricsLineBreak.neighbour(of: index, by: -1, in: lines) { touched.insert(other) }
        if kind == .next, let other = LyricsLineBreak.neighbour(of: index, by: 1, in: lines) { touched.insert(other) }
        return rows.filter { touched.contains($0.line) }.map(\.text)
    }

    /// The words that go (to the second line, or to the neighbour) lit.
    private func moves(_ index: Int) -> Bool {
        kind == .previous ? index <= word : index >= word
    }

    private func chip(_ index: Int) -> some View {
        let moves = moves(index)
        let selected = index == word
        return Button {
            withAnimation(.smooth(duration: 0.3)) { word = index }
        } label: {
            Text(words[index])
                .font(.title2.weight(.bold))
                .foregroundStyle(.white.opacity(moves ? 1 : 0.4))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background {
                    if moves && !selected {
                        Capsule().fill(.white.opacity(0.08))
                    }
                }
                .glassEffect(selected ? .regular.tint(.white.opacity(0.25)).interactive() : .identity, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Cut before the first word, there's nothing to cut.
        .disabled(kind == .split && index == 0)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
