import SwiftUI

/// Sign-in screen button that opens the app showing only downloaded music,
/// so a sign-out while out of signal doesn't lock the user out of it.
/// Hidden when nothing is downloaded.
public struct PlayDownloadsButton: View {
    @ObservedObject private var downloads = DownloadManager.shared
    public init() {}
    public var body: some View {
        let count = downloads.completed.count
        if count > 0 {
            VStack(spacing: 6) {
                Button {
                    ConnectivityStore.shared.setDownloadsOnly(true)
                } label: {
                    Label("Play Downloaded Music", systemImage: "arrow.down.circle.fill")
                        .font(.headline)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                Text("\(count) downloaded track\(count == 1 ? "" : "s"). No sign-in or connection needed.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }
}
