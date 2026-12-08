import SwiftUI

/// Settings section listing the artists whose new releases download
/// automatically, with a button to check now. Shown in iPhone and Mac
/// download settings once at least one artist is kept up to date.
public struct WatchedArtistsSection: View {
    @ObservedObject private var watch = ArtistWatchStore.shared

    public init() {}

    public var body: some View {
        if !watch.artists.isEmpty {
            Section {
                ForEach(watch.artists) { artist in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(artist.name)
                            if let found = artist.lastFoundDate, artist.lastFound > 0 {
                                Text("\(artist.lastFound) new \(artist.lastFound == 1 ? "track" : "tracks") \(found.formatted(.relative(presentation: .named)))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        #if os(macOS)
                        Button("Stop") { watch.unwatch(artist.id) }
                            .help("Stop downloading new releases. Downloads already made stay.")
                        #endif
                    }
                    #if os(iOS)
                    .swipeActions {
                        Button(role: .destructive) { watch.unwatch(artist.id) } label: {
                            Label("Stop", systemImage: "bell.slash")
                        }
                    }
                    #endif
                }
                HStack {
                    Button(watch.checking ? "Checking…" : "Check for New Releases") {
                        Task { await watch.checkNow() }
                    }
                    .disabled(watch.checking)
                    Spacer()
                    if watch.checking {
                        ProgressView().controlSize(.small)
                    } else if let last = watch.lastCheck {
                        Text("Checked \(last.formatted(.relative(presentation: .named)))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Download New Releases")
            } footer: {
                #if os(iOS)
                Text("New tracks and albums by these artists download automatically. Bolera checks every few hours when it opens, and in the background when iOS allows. Swipe to stop; downloads already made stay.")
                #else
                Text("New tracks and albums by these artists download automatically. Bolera checks every few hours while it's open. Downloads already made stay if you stop.")
                #endif
            }
        }
    }
}
