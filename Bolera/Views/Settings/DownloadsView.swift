import SwiftUI
import BoleraCore

struct DownloadsView: View {
    @ObservedObject private var dm = DownloadManager.shared
    @EnvironmentObject var auth: AuthManager
    @AppStorage(DownloadSettings.qualityKey) private var quality = StreamQuality.original
    @AppStorage(DownloadSettings.maxBytesKey) private var maxBytes = 0
    @AppStorage(DownloadActivityController.enabledKey) private var liveActivity = true
    @AppStorage(DownloadActivityController.keepRunningKey) private var keepRunning = true

    var body: some View {
        List {
            Section {
                Picker("Download Quality", selection: $quality) {
                    ForEach(DownloadSettings.qualityOptions, id: \.kbps) { Text($0.name).tag($0.kbps) }
                }
                Picker("Storage Limit", selection: $maxBytes) {
                    ForEach(DownloadSettings.sizeOptions, id: \.bytes) { Text($0.name).tag(Int($0.bytes)) }
                }
                Toggle("Progress on Lock Screen", isOn: Binding(
                    get: { liveActivity },
                    set: { liveActivity = $0; DownloadActivityController.isEnabled = $0 }))
                if DownloadActivityController.canKeepRunning {
                    Toggle("Keep Bolera Running", isOn: Binding(
                        get: { keepRunning },
                        set: { keepRunning = $0; DownloadActivityController.keepRunning = $0 }))
                }
            } footer: {
                Text("Quality applies to new downloads; tracks already downloaded keep their quality. Original saves the file as stored on your server. Capped downloads are saved as MP3. When the storage limit is reached, downloading pauses until you free space or raise the limit. Downloads carry on when you leave Bolera; their progress shows on the Lock Screen and in the Dynamic Island. Keep Bolera Running asks iOS to let Bolera keep working until a batch finishes, so progress stays up to date; iOS shows its own progress for this and may stop it early.")
            }
            .onChange(of: quality) { _, _ in NotificationCenter.default.post(name: DownloadSettings.didChange, object: nil) }
            .onChange(of: maxBytes) { _, _ in NotificationCenter.default.post(name: DownloadSettings.didChange, object: nil) }

            WatchedArtistsSection()

            Section {
                HStack {
                    Text("Downloaded Tracks")
                    Spacer()
                    Text("\(dm.completed.count)")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("Storage Used")
                    Spacer()
                    Text(maxBytes > 0
                         ? "\(formattedSize(dm.bytesOnDisk)) of \(formattedSize(Int64(maxBytes)))"
                         : formattedSize(dm.bytesOnDisk))
                        .foregroundStyle(.secondary)
                }
                Button(role: .destructive) {
                    dm.deleteAll()
                } label: {
                    Text("Delete All Downloads")
                }
                .disabled(dm.completed.isEmpty)
            }

            if !dm.inProgress.isEmpty {
                // Only the few running downloads get rows; a bulk download can
                // queue hundreds, and a row each made this screen crawl.
                Section("Downloading") {
                    if dm.pausedForStorage {
                        Label("Paused: storage limit reached. Delete downloads or raise the limit to carry on.", systemImage: "externaldrive.badge.exclamationmark")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                    ForEach(dm.activeDownloadIds, id: \.self) { id in
                        ActiveDownloadRow(id: id, name: dm.metadata[id]?.Name ?? id)
                            .swipeActions {
                                Button(role: .destructive) { dm.cancel(id) } label: { Label("Cancel", systemImage: "xmark") }
                            }
                    }
                    if dm.queuedCount > 0 {
                        Text("\(dm.queuedCount) more waiting")
                            .foregroundStyle(.secondary)
                    }
                    Button("Cancel All Downloads", role: .destructive) { dm.cancelAll() }
                }
            }

            if !dm.completed.isEmpty {
                Section("Available Offline") {
                    ForEach(Array(dm.completed).sorted { (dm.metadata[$0]?.Name ?? "") < (dm.metadata[$1]?.Name ?? "") }, id: \.self) { id in
                        downloadRow(id: id)
                    }
                }
            }
        }
        .navigationTitle("Downloads")
    }

    @ViewBuilder
    private func downloadRow(id: String) -> some View {
        let item = dm.metadata[id]
        HStack(spacing: 12) {
            JellyfinImage(itemId: item?.AlbumId ?? id, tag: item?.AlbumPrimaryImageTag, maxWidth: 120, cornerRadius: 6)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading) {
                Text(item?.Name ?? id).lineLimit(1)
                Text(item?.primaryArtistName ?? "")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if let item = item {
                Button {
                    AudioPlayer.shared.play(items: [item])
                } label: {
                    Image(systemName: "play.circle").font(.title2)
                }
                .buttonStyle(.plain)
            }
        }
        .swipeActions {
            Button(role: .destructive) { dm.delete(id) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func formattedSize(_ bytes: Int64) -> String {
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useMB, .useGB]
        fmt.countStyle = .file
        return fmt.string(fromByteCount: bytes)
    }
}

/// One running download's progress. Observes only `DownloadProgressState`, so
/// byte updates redraw this row and nothing else.
private struct ActiveDownloadRow: View {
    let id: String
    let name: String
    @ObservedObject private var progress = DownloadProgressState.shared

    var body: some View {
        VStack(alignment: .leading) {
            Text(name).lineLimit(1)
            let p = progress.bytes[id]
            ProgressView(value: p?.fraction ?? 0)
            Text(p.map { "\(sizeText($0.received)) / \(sizeText($0.total))" } ?? "Starting…")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
