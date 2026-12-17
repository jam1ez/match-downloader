import AVFoundation
import SwiftUI

struct ScoutingWatchProgress: Codable {
    var order: [String] = []
    var watched: Set<String> = []
    var flagged: Set<String> = []
    var currentID: String?

    static func read(planID: String, defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key(planID)),
              let result = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return result
    }

    static func append(_ ids: [String], planID: String) {
        guard !ids.isEmpty else { return }
        var progress = read(planID: planID)
        progress.include(ids)
        progress.save(planID: planID)
    }

    private static func key(_ planID: String) -> String { "scouting.watch.\(planID)" }

    mutating func include(_ ids: [String]) {
        var seen = Set(order)
        order += ids.map { $0.uppercased() }.filter { seen.insert($0).inserted }
    }

    func save(planID: String, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key(planID))
    }
}

struct ScoutingWatchEntry: Identifiable {
    let id: String
    let title: String
    let playback: Playback?
    let preview: PreviewItem?
}

struct ScoutingWatchQueue: Identifiable {
    let id: String
    let entries: [ScoutingWatchEntry]
}

struct ScoutingWatchSheet: View {
    let queue: ScoutingWatchQueue
    @State private var progress = ScoutingWatchProgress()
    @State private var index = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if queue.entries.indices.contains(index) {
        let entry = queue.entries[index]
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text(entry.title).font(.headline).lineLimit(1)
                Spacer()
                Menu("\(index + 1) of \(queue.entries.count)") {
                    if !progress.flagged.isEmpty {
                        Section("Flagged") {
                            ForEach(queue.entries.filter { progress.flagged.contains($0.id) }) { item in
                                Button(item.title) { select(item.id) }
                            }
                        }
                    }
                    Section("Picks") {
                        ForEach(queue.entries) { item in
                            Button(item.title, systemImage: progress.watched.contains(item.id) ? "checkmark" : "play") {
                                select(item.id)
                            }
                        }
                    }
                }
                .fixedSize()
            }

            WatchPlayer(entry: entry) {
                if queue.entries[index].id == entry.id { finish() }
            }
            .id(entry.id)
            .aspectRatio(16.0 / 9, contentMode: .fit)

            HStack(spacing: 12) {
                Button(progress.flagged.contains(entry.id) ? "Remove Flag" : "Flag",
                       systemImage: progress.flagged.contains(entry.id) ? "flag.fill" : "flag") {
                    update {
                        if !$0.flagged.insert(entry.id).inserted { $0.flagged.remove(entry.id) }
                    }
                }
                if progress.watched.contains(entry.id) {
                    Label("Watched", systemImage: "checkmark").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Previous") { move(to: index - 1) }.disabled(index == 0)
                if index + 1 < queue.entries.count {
                    Button("Next") { move(to: index + 1) }
                }
                Button(index + 1 < queue.entries.count ? "Watched & Next" : "Mark Watched") { finish() }
                    .buttonStyle(.glassProminent)
                    .disabled(index + 1 == queue.entries.count && progress.watched.contains(entry.id))
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 720)
        .onAppear {
            progress = ScoutingWatchProgress.read(planID: queue.id)
            let unfinished = queue.entries.firstIndex { !progress.watched.contains($0.id) }
            let resume = queue.entries.firstIndex { $0.id == progress.currentID && !progress.watched.contains($0.id) }
            move(to: resume ?? unfinished ?? 0)
        }
        } else {
            ContentUnavailableView("No Matches to Watch", systemImage: "play.slash")
                .frame(width: 480, height: 240)
        }
    }

    private func select(_ id: String) {
        if let index = queue.entries.firstIndex(where: { $0.id == id }) { move(to: index) }
    }

    private func move(to position: Int) {
        guard queue.entries.indices.contains(position) else { return }
        index = position
        update { $0.currentID = queue.entries[position].id }
    }

    private func finish() {
        let finished = queue.entries[index].id
        if index + 1 < queue.entries.count { index += 1 }
        update {
            $0.watched.insert(finished)
            $0.currentID = queue.entries[index].id
        }
    }

    private func update(_ edit: (inout ScoutingWatchProgress) -> Void) {
        var latest = ScoutingWatchProgress.read(planID: queue.id)
        latest.include(queue.entries.map(\.id))
        edit(&latest)
        latest.save(planID: queue.id)
        progress = latest
    }
}

private struct WatchPlayer: View {
    let entry: ScoutingWatchEntry
    let finished: () -> Void
    @State private var player = AVPlayer()
    @State private var bridge = PreviewBridge()

    var body: some View {
        if let playback = entry.playback {
            NativePlayerView(player: player, keyboard: true)
                .onAppear {
                    player.replaceCurrentItem(with: AVPlayerItem(url: playback.url))
                    player.play()
                }
                .onDisappear {
                    player.pause()
                    player.replaceCurrentItem(with: nil)
                }
                .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { note in
                    if let item = note.object as? AVPlayerItem, item === player.currentItem { finished() }
                }
        } else if let preview = entry.preview {
            EmbeddedPreview(item: preview, bridge: bridge)
                .overlay {
                    if let error = bridge.error {
                        VStack(spacing: 8) {
                            Text(error).multilineTextAlignment(.center)
                            if let url = preview.recordingURL { Link("Open at Match Start", destination: url) }
                        }
                        .padding(16)
                        .glassEffect(.regular, in: .rect(cornerRadius: 16))
                    }
                }
        }
    }
}
