import SwiftUI
import UIKit
import BoleraCore

// MARK: - Keep the screen on

/// Keeps the iPhone awake while any sharing screen is showing. Counted, so
/// pushing from one sharing screen to another doesn't let it sleep between.
@MainActor
enum ScreenAwake {
    private static var holders = 0
    static func acquire() {
        holders += 1
        UIApplication.shared.isIdleTimerDisabled = true
    }
    static func release() {
        holders = max(0, holders - 1)
        if holders == 0 { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

private struct KeepAwake: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { ScreenAwake.acquire() }
            .onDisappear { ScreenAwake.release() }
    }
}

extension View {
    /// Sharing mode: the screen stays on while this view is shown.
    func keepsScreenAwake() -> some View { modifier(KeepAwake()) }
}

// MARK: - Downloaded section row

/// An album in the Mac's library.
struct MacAlbum: Hashable {
    let key: String
    let name: String
}

/// Row in Library › Downloaded, shown when a Mac is sharing its library.
struct MacLibraryRow: View {
    @ObservedObject private var share = ShareClient.shared
    @State private var showCopy = false

    var body: some View {
        if let name = share.macName {
            macRow(name)
            if share.isConnected {
                Button { showCopy = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "square.and.arrow.up.on.square").frame(width: 28).foregroundStyle(.tint)
                        Text("Copy iPhone Downloads to Mac")
                        Spacer()
                        if share.copying {
                            Text("\(share.copyDone)/\(share.copyTotal)").foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .sheet(isPresented: $showCopy) { NavigationStack { CopyToMacView() } }
            }
        }
    }

    @ViewBuilder
    private func macRow(_ name: String) -> some View {
            NavigationLink { MacLibraryView() } label: {
                HStack(spacing: 12) {
                    Image(systemName: "laptopcomputer").frame(width: 28).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                        Text(share.isConnected ? "Downloaded on your Mac" : "Waiting for iCloud to connect")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if share.isConnected {
                        Text("\(share.library?.tracks.count ?? 0)").foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }
    }
}

// MARK: - Mac library

private extension BaseItem {
    /// Groups tracks into albums: the album id, else the album name.
    var macAlbumKey: String { AlbumId ?? Album ?? Id }
    /// Groups tracks by artist: the album artist, else the track artist.
    var macArtistName: String { AlbumArtist?.isEmpty == false ? AlbumArtist! : primaryArtistName }
}

/// Sorted track list helpers shared by the Mac screens.
private enum MacTracks {
    static func ordered(_ t: [BaseItem]) -> [BaseItem] {
        t.sorted {
            ($0.macArtistName, $0.Album ?? "", $0.ParentIndexNumber ?? 0, $0.IndexNumber ?? 0)
                < ($1.macArtistName, $1.Album ?? "", $1.ParentIndexNumber ?? 0, $1.IndexNumber ?? 0)
        }
    }
    /// One representative track per album, by album name.
    static func albums(_ t: [BaseItem]) -> [BaseItem] {
        var seen = Set<String>()
        return t.filter { seen.insert($0.macAlbumKey).inserted }
            .sorted { ($0.Album ?? "").localizedCaseInsensitiveCompare($1.Album ?? "") == .orderedAscending }
    }
}

struct MacLibraryView: View {
    @ObservedObject private var share = ShareClient.shared
    @State private var mode: Mode = .artists
    @State private var search = ""
    @State private var showCopy = false

    enum Mode: String, CaseIterable { case artists = "Artists", albums = "Albums", tracks = "Tracks" }

    var body: some View {
        ProGated(feature: "Mac Library", blurb: "Play the music downloaded on your Mac over your home network, with no server needed, and copy your iPhone's downloads to it.") {
            content
        }
        .navigationTitle(share.macName ?? "Mac")
        .keepsScreenAwake()
    }

    @ViewBuilder
    private var content: some View {
        switch share.state {
        case .connected:
            library
        case .needsKey:
            message("Connecting through iCloud",
                    "Your Mac is sharing, but iCloud hasn't given this iPhone the sharing key yet. Make sure both are signed in to the same Apple ID. This can take a few minutes the first time.",
                    icon: "icloud")
        case .failed(let err):
            message("Couldn't reach your Mac", err, icon: "exclamationmark.triangle")
        default:
            message("Looking for your Mac",
                    "Open Bolera on your Mac on the same network, with sharing on in Settings › Pro.",
                    icon: "laptopcomputer")
        }
    }

    private func message(_ title: String, _ text: String, icon: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(.tint)
            Text(title).font(.title3.bold())
            Text(text).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tracks: [BaseItem] {
        let all = share.library?.tracks ?? []
        let q = search.trimmingCharacters(in: .whitespaces)
        let filtered = q.isEmpty ? all : all.filter {
            $0.Name.localizedCaseInsensitiveContains(q) ||
            $0.macArtistName.localizedCaseInsensitiveContains(q) ||
            $0.primaryArtistName.localizedCaseInsensitiveContains(q) ||
            ($0.Album ?? "").localizedCaseInsensitiveContains(q)
        }
        return MacTracks.ordered(filtered)
    }

    private var library: some View {
        let list = tracks
        return ScrollView {
            Picker("", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            if list.isEmpty {
                Text(search.isEmpty ? "Your Mac has no downloaded music yet." : "No matches.")
                    .foregroundStyle(.secondary).padding(.top, 40)
            } else {
                switch mode {
                case .artists: artistList(list)
                case .albums:  MacAlbumGrid(albums: MacTracks.albums(list))
                case .tracks:  trackList(list)
                }
            }
            Color.clear.frame(height: 100)
        }
        .searchable(text: $search, prompt: "Search your Mac")
        .refreshable { await share.refresh() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showCopy = true } label: { Label("Copy to Mac", systemImage: "square.and.arrow.up.on.square") }
            }
        }
        .sheet(isPresented: $showCopy) {
            NavigationStack { CopyToMacView() }
        }
    }

    private func artistList(_ list: [BaseItem]) -> some View {
        let byArtist = Dictionary(grouping: list, by: \.macArtistName)
        let names = byArtist.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return LazyVStack(spacing: 0) {
            ForEach(names, id: \.self) { name in
                let tracks = byArtist[name] ?? []
                let albumCount = Set(tracks.map(\.macAlbumKey)).count
                NavigationLink { MacArtistView(name: name) } label: {
                    HStack(spacing: 12) {
                        MacArtwork(artworkId: tracks.first?.artworkItemId ?? "")
                            .frame(width: 48, height: 48)
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).lineLimit(1)
                            Text("\(albumCount) album\(albumCount == 1 ? "" : "s") · \(tracks.count) track\(tracks.count == 1 ? "" : "s")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 76)
            }
        }
        .padding(.vertical)
    }

    private func trackList(_ list: [BaseItem]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(list.enumerated()), id: \.element.Id) { idx, t in
                MacTrackRow(track: t) { AudioPlayer.shared.play(items: list, startAt: idx) }
                Divider().padding(.leading, 68)
            }
        }
        .padding(.vertical)
    }
}

/// Grid of albums from the Mac; each opens its album page.
private struct MacAlbumGrid: View {
    let albums: [BaseItem]

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 18) {
            ForEach(albums, id: \.macAlbumKey) { t in
                NavigationLink { MacAlbumView(album: MacAlbum(key: t.macAlbumKey, name: t.Album ?? t.Name)) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Color.clear.aspectRatio(1, contentMode: .fit)
                            .overlay(MacArtwork(artworkId: t.artworkItemId))
                        Text(t.Album ?? t.Name).font(.subheadline).lineLimit(1)
                        Text(t.macArtistName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding()
    }
}

struct MacArtistView: View {
    let name: String
    @ObservedObject private var share = ShareClient.shared

    var body: some View {
        let tracks = MacTracks.ordered((share.library?.tracks ?? []).filter { $0.macArtistName == name })
        ScrollView {
            HStack(spacing: 12) {
                Button { AudioPlayer.shared.play(items: tracks) } label: {
                    Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                Button { AudioPlayer.shared.play(items: tracks.shuffled()) } label: {
                    Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(tracks.isEmpty)
            .padding(.horizontal)
            .padding(.top)
            MacAlbumGrid(albums: MacTracks.albums(tracks))
            Color.clear.frame(height: 100)
        }
        .navigationTitle(name)
        .keepsScreenAwake()
    }
}

struct MacAlbumView: View {
    let album: MacAlbum
    @ObservedObject private var share = ShareClient.shared

    private var tracks: [BaseItem] {
        (share.library?.tracks ?? []).filter { $0.macAlbumKey == album.key }
            .sorted { ($0.ParentIndexNumber ?? 0, $0.IndexNumber ?? 0, $0.Name) < ($1.ParentIndexNumber ?? 0, $1.IndexNumber ?? 0, $1.Name) }
    }

    var body: some View {
        let list = tracks
        ScrollView {
            VStack(spacing: 12) {
                MacArtwork(artworkId: list.first?.artworkItemId ?? album.key)
                    .frame(width: 220, height: 220)
                Text(album.name).font(.title2.bold()).multilineTextAlignment(.center)
                if let artist = list.first?.macArtistName {
                    Text(artist).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    Button { AudioPlayer.shared.play(items: list) } label: {
                        Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    Button { AudioPlayer.shared.play(items: list.shuffled()) } label: {
                        Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(list.isEmpty)
                .padding(.horizontal)
            }
            .padding(.top)
            LazyVStack(spacing: 0) {
                ForEach(Array(list.enumerated()), id: \.element.Id) { idx, t in
                    MacTrackRow(track: t, showArt: false) { AudioPlayer.shared.play(items: list, startAt: idx) }
                    Divider().padding(.leading, 16)
                }
            }
            .padding(.vertical)
            Color.clear.frame(height: 100)
        }
        .navigationTitle(album.name)
        .navigationBarTitleDisplayMode(.inline)
        .keepsScreenAwake()
    }
}

private struct MacTrackRow: View {
    let track: BaseItem
    var showArt = true
    let play: () -> Void

    var body: some View {
        Button(action: play) {
            HStack(spacing: 12) {
                if showArt {
                    MacArtwork(artworkId: track.artworkItemId).frame(width: 44, height: 44)
                } else {
                    Text(track.IndexNumber.map(String.init) ?? "").font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary).frame(width: 24)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.Name).lineLimit(1)
                    Text(showArt ? "\(track.primaryArtistName) · \(track.Album ?? "")" : track.primaryArtistName)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Cover art served by the Mac.
private struct MacArtwork: View {
    let artworkId: String

    var body: some View {
        AsyncImage(url: ShareClient.shared.artworkURL(for: artworkId)) { phase in
            if let image = phase.image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.white.opacity(0.06)
                    Image(systemName: "music.note").foregroundStyle(.secondary)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Copy to Mac

/// Pick downloaded artists, albums or tracks on this iPhone and copy them to
/// the Mac. Selection is kept per track, so the three views share it: ticking
/// an artist ticks all their albums and tracks.
struct CopyToMacView: View {
    @ObservedObject private var share = ShareClient.shared
    @ObservedObject private var dm = DownloadManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var mode: Mode = .artists
    @State private var search = ""

    enum Mode: String, CaseIterable { case artists = "Artists", albums = "Albums", tracks = "Tracks" }

    private struct Group: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        /// Tracks not on the Mac yet.
        let copyable: [String]
        let total: Int
    }

    /// Downloaded tracks on this iPhone, filtered by the search.
    private var items: [BaseItem] {
        let all = dm.completed.compactMap { dm.metadata[$0] }
        let q = search.trimmingCharacters(in: .whitespaces)
        let filtered = q.isEmpty ? all : all.filter {
            $0.Name.localizedCaseInsensitiveContains(q) ||
            $0.macArtistName.localizedCaseInsensitiveContains(q) ||
            ($0.Album ?? "").localizedCaseInsensitiveContains(q)
        }
        return MacTracks.ordered(filtered)
    }

    private func groups(_ items: [BaseItem]) -> [Group] {
        func make(_ id: String, _ title: String, _ sub: String, _ tracks: [BaseItem]) -> Group {
            Group(id: id, title: title, subtitle: sub,
                  copyable: tracks.filter { !share.macHas($0.Id) }.map(\.Id), total: tracks.count)
        }
        switch mode {
        case .artists:
            return Dictionary(grouping: items, by: \.macArtistName).map { name, t in
                let albums = Set(t.map(\.macAlbumKey)).count
                return make(name, name, "\(albums) album\(albums == 1 ? "" : "s")", t)
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .albums:
            return Dictionary(grouping: items, by: \.macAlbumKey).map { key, t in
                make(key, t.first?.Album ?? t.first?.Name ?? "", t.first?.macArtistName ?? "", t)
            }
            .sorted { ($0.subtitle, $0.title) < ($1.subtitle, $1.title) }
        case .tracks:
            return items.map { make($0.Id, $0.Name, "\($0.macArtistName) · \($0.Album ?? "")", [$0]) }
        }
    }

    var body: some View {
        let list = items
        let rows = groups(list)
        let chosen = list.filter { selected.contains($0.Id) && !share.macHas($0.Id) }
        List {
            if share.copying || share.copyTotal > 0 {
                Section {
                    if share.copying {
                        ProgressView(value: Double(share.copyDone + share.copyFailed), total: Double(max(share.copyTotal, 1)))
                        Text("Copying \(min(share.copyDone + share.copyFailed + 1, share.copyTotal)) of \(share.copyTotal): \(share.copyCurrent ?? "")")
                            .font(.callout).lineLimit(1)
                        Button("Stop Copying", role: .destructive) { share.cancelCopy() }
                    } else {
                        Label("Copied \(share.copyDone) of \(share.copyTotal) tracks\(share.copyFailed > 0 ? ", \(share.copyFailed) failed" : "")",
                              systemImage: share.copyFailed > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                    }
                } footer: {
                    Text("Keep Bolera open on both devices until copying finishes. The screen stays on meanwhile.")
                }
            }
            Section {
                Picker("", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            }
            Section {
                if rows.isEmpty {
                    Text(search.isEmpty ? "Nothing is downloaded on this iPhone yet." : "No matches.")
                        .foregroundStyle(.secondary)
                }
                ForEach(rows) { g in row(g) }
            } header: {
                HStack {
                    Text("Downloaded on this iPhone")
                    Spacer()
                    let visible = Set(rows.flatMap(\.copyable))
                    let allOn = !visible.isEmpty && visible.isSubset(of: selected)
                    Button(allOn ? "Select None" : "Select All") {
                        if allOn { selected.subtract(visible) } else { selected.formUnion(visible) }
                    }
                    .font(.caption)
                    .disabled(share.copying || visible.isEmpty)
                }
            }
        }
        .searchable(text: $search, prompt: "Search downloads")
        .navigationTitle("Copy to \(share.macName ?? "Mac")")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                share.copyToMac(chosen)
                selected = []
            } label: {
                Text(chosen.isEmpty ? "Choose What to Copy" : "Copy \(chosen.count) Track\(chosen.count == 1 ? "" : "s")")
                    .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(chosen.isEmpty || share.copying || !share.isConnected)
            .padding()
            .background(.bar)
        }
        .keepsScreenAwake()
        .interactiveDismissDisabled(share.copying)
    }

    private func row(_ g: Group) -> some View {
        let onMac = g.copyable.isEmpty
        let picked = g.copyable.filter { selected.contains($0) }.count
        let icon = onMac ? "checkmark.circle.fill"
            : picked == g.copyable.count ? "checkmark.circle.fill"
            : picked > 0 ? "minus.circle.fill" : "circle"
        let detail: String = {
            if onMac { return "\(g.subtitle) · already on Mac" }
            if mode == .tracks { return g.subtitle }
            return "\(g.subtitle) · \(g.copyable.count) of \(g.total) track\(g.total == 1 ? "" : "s") to copy"
        }()
        return Button {
            if picked == g.copyable.count { selected.subtract(g.copyable) } else { selected.formUnion(g.copyable) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .foregroundStyle(onMac ? Color.secondary : Color.boleraAccent)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(g.title).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onMac || share.copying)
    }
}
