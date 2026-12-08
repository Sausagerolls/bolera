import Foundation
import Combine
import Network
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Tiny append-only debug log written to the app's Documents directory, so
/// diagnostics survive a trip (device off-USB) and can be pulled afterwards
/// with `devicectl device copy from`. Also NSLogs. iOS 17+ devices don't stream
/// to idevicesyslog, so a file is the only reliable capture.
public enum DebugLog {
    private static let q = DispatchQueue(label: "bolera.debuglog")
    /// Cap the on-disk log; when exceeded the file is truncated (start fresh).
    /// Unbounded growth both eats storage and lengthens the exposure window
    /// for anything sensitive that slips into a log line.
    private static let maxBytes: UInt64 = 5 * 1024 * 1024
    public static let url: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return dir.appendingPathComponent("bolera-debug.log")
    }()
    public static func write(_ msg: String) {
        // Never persist credentials: strip any api_key/token query value that a
        // caller forgot to redact before logging.
        let safe = redact(msg)
        NSLog("%@", safe)
        q.async {
            let line = "\(Date()) \(safe)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64, size > maxBytes {
                try? FileManager.default.removeItem(at: url)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                h.seekToEndOfFile()
                h.write(data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Masks credential-bearing query parameters in a URL for safe logging.
    public static func redacted(_ url: URL) -> String { redact(url.absoluteString) }

    private static func redact(_ s: String) -> String {
        let lower = s.lowercased()
        guard lower.contains("api_key") || lower.contains("apikey") || s.contains("Token") else { return s }
        return s
            .replacingOccurrences(of: #"(?i)(api_?key)=[^&\s"]+"#, with: "$1=***",
                                  options: .regularExpression)
            .replacingOccurrences(of: #"Token=\"[^\"]+\""#, with: "Token=\"***\"",
                                  options: .regularExpression)
    }
}

/// Disk cache for library lists (artists, albums, playlists, home sections).
/// Used to show data instantly on view appear, then refresh in background.
/// Lives here (not its own file) because Xcode flat-pbxproj sometimes drops
/// freshly-added files from the compile batch on first build.
public final class LibraryCache: @unchecked Sendable {
    public static let shared = LibraryCache()

    private let dir: URL = {
        // Application Support (not Caches): the prefetched artist/album/track
        // lists are small JSON and should survive iOS purging the Caches
        // directory under memory pressure — otherwise the library reloads slowly
        // from the server after every low-memory event.
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let d = base.appendingPathComponent("LibraryCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    public init() {
        NotificationCenter.default.addObserver(forName: Notification.Name("boleraDidLogout"), object: nil, queue: nil) { [weak self] _ in
            self?.clear()
        }
    }

    public func read<T: Decodable>(_ key: String, as type: T.Type) -> T? {
        let p = dir.appendingPathComponent(key + ".json")
        guard let data = try? Data(contentsOf: p) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public func write<T: Encodable>(_ key: String, value: T) {
        let p = dir.appendingPathComponent(key + ".json")
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: p, options: .atomic)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}

/// View-model for home screen + simple library caches.
/// Reads cached lists from disk on init so the home screen has data instantly,
/// then refresh() fetches fresh data and overwrites the cache.
@MainActor
public final class LibraryStore: ObservableObject {
    @Published public var recentlyAdded: [BaseItem] = []          // albums
    @Published public var recentlyPlayed: [BaseItem] = []         // tracks ("Recent Tracks")
    @Published public var recentlyPlayedAlbums: [BaseItem] = []   // albums ("Recent Albums")
    @Published public var topPlayedTracks: [BaseItem] = []        // tracks ("Top Played Tracks")
    @Published public var favoriteAlbums: [BaseItem] = []
    @Published public var favoriteTracks: [BaseItem] = []         // tracks ("Favorite Tracks")
    @Published public var lastError: String?

    public init() {
        loadCached()
    }

    private func loadCached() {
        recentlyAdded = LibraryCache.shared.read("home.recentlyAdded", as: [BaseItem].self) ?? []
        recentlyPlayed = LibraryCache.shared.read("home.recentlyPlayed", as: [BaseItem].self) ?? []
        recentlyPlayedAlbums = LibraryCache.shared.read("home.recentlyPlayedAlbums", as: [BaseItem].self) ?? []
        topPlayedTracks = LibraryCache.shared.read("home.topPlayedTracks", as: [BaseItem].self) ?? []
        favoriteAlbums = LibraryCache.shared.read("home.favoriteAlbums", as: [BaseItem].self) ?? []
        favoriteTracks = LibraryCache.shared.read("home.favoriteTracks", as: [BaseItem].self) ?? []
        // Seed the Recently Played widget from cache so it has content on a cold
        // launch before the network refresh lands.
        RecentTracksWidgetExport.export(recentlyPlayed, client: nil)
    }

    public func refresh(client: JellyfinClient) async {
        async let added = client.recentlyAdded()
        async let playedTracks = client.recentlyPlayed(limit: 60)
        async let topTracks = client.topPlayedTracks()
        async let favs = client.favorites(type: "MusicAlbum")
        async let favTracksReq = client.favorites(type: "Audio")
        do {
            let (a, pt, tt, fav, favTr) = try await (added, playedTracks, topTracks, favs, favTracksReq)
            let visibility = LibraryVisibilityStore.shared
            // Resolve hidden libraries' album/artist IDs so the filter below
            // catches tracks (whose ParentId is their album, not the library).
            await visibility.refresh(client: client)
            let ignored = IgnoredTracksStore.shared
            // "Recent Albums" = the distinct albums of recently-played tracks.
            // Jellyfin doesn't reliably flag the albums themselves as played, so
            // a MusicAlbum+IsPlayed query comes back empty — derive instead.
            let recentAlbums = Self.distinctAlbums(from: pt)
            // Albums get the visibility filter; track lists also get the ignore filter.
            recentlyAdded = visibility.filter(a)
            recentlyPlayed = Array(ignored.filter(visibility.filter(pt)).prefix(24))
            RecentTracksWidgetExport.export(recentlyPlayed, client: client)
            recentlyPlayedAlbums = recentAlbums
            topPlayedTracks = ignored.filter(visibility.filter(tt))
            favoriteAlbums = visibility.filter(fav)
            favoriteTracks = ignored.filter(visibility.filter(favTr))
            lastError = nil
            // Cache the unfiltered server response so toggling visibility/ignore
            // shows the right state next launch.
            LibraryCache.shared.write("home.recentlyAdded", value: a)
            LibraryCache.shared.write("home.recentlyPlayed", value: pt)
            LibraryCache.shared.write("home.recentlyPlayedAlbums", value: recentAlbums)
            LibraryCache.shared.write("home.topPlayedTracks", value: tt)
            LibraryCache.shared.write("home.favoriteAlbums", value: fav)
            LibraryCache.shared.write("home.favoriteTracks", value: favTr)
        } catch is CancellationError {
            // Refresh superseded — keep prior state.
        } catch let err as URLError where err.code == .cancelled {
            // Same — silent on cancellation.
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Re-applies the visibility + ignore filters to the cached lists without
    /// hitting the server. Call after the user toggles a library or ignores
    /// a track so the UI reflects the change immediately.
    public func reapplyFilters() {
        let visibility = LibraryVisibilityStore.shared
        let ignored = IgnoredTracksStore.shared
        func cached(_ key: String) -> [BaseItem] { LibraryCache.shared.read(key, as: [BaseItem].self) ?? [] }
        recentlyAdded = visibility.filter(cached("home.recentlyAdded"))
        recentlyPlayed = Array(ignored.filter(visibility.filter(cached("home.recentlyPlayed"))).prefix(24))
        RecentTracksWidgetExport.export(recentlyPlayed, client: nil)
        recentlyPlayedAlbums = cached("home.recentlyPlayedAlbums")   // derived stubs; already scoped
        topPlayedTracks = ignored.filter(visibility.filter(cached("home.topPlayedTracks")))
        favoriteAlbums = visibility.filter(cached("home.favoriteAlbums"))
        favoriteTracks = ignored.filter(visibility.filter(cached("home.favoriteTracks")))
    }

    /// Distinct album items derived from a list of tracks, most-recent first.
    /// Used for "Recent Albums" (the albums of recently-played tracks). The
    /// stubs carry the album id as their own id, so artwork (`Items/{id}/Images`)
    /// and navigation to the album detail both resolve.
    static func distinctAlbums(from tracks: [BaseItem], limit: Int = 24) -> [BaseItem] {
        var seen = Set<String>()
        var out: [BaseItem] = []
        for t in tracks {
            guard let aid = t.AlbumId, !aid.isEmpty, seen.insert(aid).inserted else { continue }
            out.append(BaseItem.stub(id: aid, name: t.Album ?? t.Name, type: "MusicAlbum"))
            if out.count >= limit { break }
        }
        return out
    }
}

/// User-chosen Offline Mode: the app stays offline, makes no server requests
/// and shows only downloaded music until it's turned off again.
public enum OfflineMode {
    public static let key = "bolera.offlineMode"
    public static let didChange = Notification.Name("boleraOfflineModeDidChange")
    /// Safe to read from any thread.
    public static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

/// Tracks whether the Jellyfin server is reachable. Driven by NWPathMonitor
/// (interface up/down) plus request outcomes — a satisfied Wi-Fi path doesn't
/// guarantee the (often LAN-only) server is reachable, so successful/failed
/// requests are the authority. Views show downloaded-only content + a banner
/// when offline and repopulate on the `didReconnect` signal.
@MainActor
public final class ConnectivityStore: ObservableObject {
    public static let shared = ConnectivityStore()

    @Published public private(set) var isOnline: Bool = !OfflineMode.isOn

    /// Offline Mode (Settings). While on, nothing probes or reconnects.
    @Published public private(set) var offlineMode: Bool = OfflineMode.isOn

    /// Show the "offline, tap to reconnect" notice: offline, but not by choice.
    public var showsOfflineNotice: Bool { !isOnline && !forcedOffline }

    /// Signed out, browsing downloaded music (e.g. the session ended while
    /// out of signal). Not saved: it lasts until the user goes to sign in.
    @Published public private(set) var downloadsOnly = false

    /// Offline by choice (Offline Mode or signed-out downloads browsing):
    /// nothing probes, reconnects or shows the offline notice.
    private var forcedOffline: Bool { offlineMode || downloadsOnly }

    public func setDownloadsOnly(_ on: Bool) {
        guard on != downloadsOnly else { return }
        downloadsOnly = on
        DebugLog.write("[Connectivity] signed-out downloads \(on ? "on" : "off")")
        if on {
            stopProbing()
            isOnline = false
        } else if !offlineMode {
            JellyfinClient.resetSession()
            isOnline = true
        }
    }

    public func setOfflineMode(_ on: Bool) {
        guard on != offlineMode else { return }
        offlineMode = on
        UserDefaults.standard.set(on, forKey: OfflineMode.key)
        DebugLog.write("[Connectivity] offline mode \(on ? "on" : "off")")
        if on {
            stopProbing()
            isOnline = false
        } else if !downloadsOnly {
            JellyfinClient.resetSession()
            isOnline = true
            reconnect.send()
        }
        NotificationCenter.default.post(name: OfflineMode.didChange, object: nil)
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.bolera.connectivity")
    private let reconnect = PassthroughSubject<Void, Never>()

    /// Fires once each time we transition offline -> online.
    public var didReconnect: AnyPublisher<Void, Never> { reconnect.eraseToAnyPublisher() }

    /// Re-probes the server while we believe we're offline, so we reconnect
    /// automatically the moment it answers — without depending on the network
    /// path flipping (it doesn't, when signal stays good). nil when online.
    private var probeTask: Task<Void, Never>?
    /// In-flight "is this failure real?" verification, so a burst of failing
    /// requests triggers only one probe.
    private var verifyTask: Task<Void, Never>?
    /// Debounces a brief NWPath "unsatisfied" (e.g. a Wi-Fi AP roam, or the
    /// gap during a Wi-Fi↔cellular handoff) so a momentary flap doesn't flip
    /// the whole app offline.
    private var pendingOfflineTask: Task<Void, Never>?
    private var pathSatisfied = true

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            DebugLog.write("[Connectivity] path satisfied=\(satisfied) expensive=\(path.isExpensive) constrained=\(path.isConstrained) ifaces=\(path.availableInterfaces.map { $0.type })")
            Task { @MainActor in
                guard let self else { return }
                self.pathSatisfied = satisfied
                guard !self.forcedOffline else { return }
                if satisfied {
                    // Interface up — cancel any pending offline and, if we were
                    // offline, verify the server is actually reachable rather
                    // than optimistically claiming online.
                    self.pendingOfflineTask?.cancel(); self.pendingOfflineTask = nil
                    if !self.isOnline { self.startProbe(immediate: true) }
                } else if self.isOnline, self.pendingOfflineTask == nil {
                    // Don't drop offline on a momentary path flap — wait out a
                    // short grace and only go offline if it's still down.
                    self.pendingOfflineTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        guard let self, !Task.isCancelled else { return }
                        self.pendingOfflineTask = nil
                        if !self.pathSatisfied { self.goOffline() }
                    }
                }
            }
        }
        monitor.start(queue: queue)
        NotificationCenter.default.addObserver(forName: Notification.Name("boleraDidLogout"),
                                               object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.stopProbing() }
        }
        // Re-probe the moment the app returns to the foreground. A background-
        // suspended app can't run the probe loop, so after being out of range
        // (or coming back from a trip) recovery would otherwise stall until a
        // network-path change or a manual action. Kicking a check on foreground
        // is what reconnects when you reopen the app.
        #if canImport(UIKit)
        let didBecomeActive = UIApplication.didBecomeActiveNotification
        #elseif canImport(AppKit)
        let didBecomeActive = NSApplication.didBecomeActiveNotification
        #endif
        #if canImport(UIKit) || canImport(AppKit)
        NotificationCenter.default.addObserver(forName: didBecomeActive,
                                               object: nil, queue: .main) { [weak self] _ in
            // Refresh the cached server IP (resolves while at home) and re-probe.
            ServerHostCache.refreshIfLocal()
            Task { @MainActor in self?.recheckNow() }
        }
        #endif
        // Resolve the server host's IP at launch too — caches it whenever we're
        // on the home network so a `.local` server is reachable off-network.
        ServerHostCache.refreshIfLocal()
    }

    /// Re-probe the server immediately if we believe we're offline. Called on
    /// app foreground and usable anywhere a prompt re-check is wanted — bypasses
    /// the probe loop's backoff so reconnection isn't delayed when you reopen
    /// the app after being out of range.
    public func recheckNow() {
        guard !isOnline, !forcedOffline else { return }
        DebugLog.write("[Connectivity] foreground — recreating session + re-probing")
        // Recreate the API session so a fresh probe (and the refresh that
        // follows recovery) don't reuse connections that went stale while we
        // were out — the thing that previously needed an app reboot to clear.
        JellyfinClient.resetSession()
        probeTask?.cancel(); probeTask = nil
        startProbe(immediate: true)
    }

    /// Manual "try again" — used by the offline banner. Recreates the session
    /// and optimistically goes online, firing a refresh; if the server really
    /// is unreachable the next failed request just flips back offline. Mirrors
    /// what an app reboot did, without the reboot.
    public func forceReconnect() {
        guard !forcedOffline else { return }
        DebugLog.write("[Connectivity] manual reconnect requested")
        JellyfinClient.resetSession()
        stopProbing()
        isOnline = true
        reconnect.send()
    }

    /// Call from any successful network request — the server is reachable.
    public func noteSuccess() {
        guard !forcedOffline else { return }
        stopProbing()
        if !isOnline {
            isOnline = true
            reconnect.send()
        }
    }

    /// Call from a failed request. Only connectivity-class URLErrors are
    /// candidates (HTTP 4xx/5xx and decode errors mean the server IS reachable).
    /// A single failure does NOT drop us offline — a transient cellular blip or
    /// one slow response shouldn't blank the app — instead we confirm with a
    /// quick probe and only go offline if the server is genuinely unreachable.
    public func noteFailure(_ error: Error) {
        guard !forcedOffline, Self.isConnectivityError(error), isOnline,
              verifyTask == nil, probeTask == nil else { return }
        let base = AuthManager.shared.serverURL
        verifyTask = Task { [weak self] in
            let reachable = await Self.serverReachable(base: base)
            guard let self else { return }
            self.verifyTask = nil
            if !reachable { self.goOffline() }
        }
    }

    /// Flip offline and start re-probing the server until it answers.
    private func goOffline() {
        guard !forcedOffline else { return }
        if isOnline { DebugLog.write("[Connectivity] → offline"); isOnline = false }
        startProbe(immediate: false)
    }

    /// Background loop that pings the server with backoff (3s → 30s) and flips
    /// back online the instant it responds. Runs only while offline.
    private func startProbe(immediate: Bool) {
        guard probeTask == nil else { return }
        verifyTask?.cancel(); verifyTask = nil
        probeTask = Task { [weak self] in
            var delayNs: UInt64 = immediate ? 0 : 3_000_000_000
            while !Task.isCancelled {
                if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
                if Task.isCancelled { return }
                let base = self?.serverBase ?? nil
                let reachable = await Self.serverReachable(base: base)
                DebugLog.write("[Connectivity] probe reachable=\(reachable)")
                if reachable {
                    self?.recoverOnline()
                    return
                }
                delayNs = min(delayNs == 0 ? 3_000_000_000 : delayNs * 2, 30_000_000_000)
            }
        }
    }

    private var serverBase: URL? { AuthManager.shared.serverURL }

    private func recoverOnline() {
        probeTask = nil
        if !isOnline {
            DebugLog.write("[Connectivity] → online (server answered probe)")
            isOnline = true
            reconnect.send()
        }
    }

    private func stopProbing() {
        probeTask?.cancel(); probeTask = nil
        verifyTask?.cancel(); verifyTask = nil
        pendingOfflineTask?.cancel(); pendingOfflineTask = nil
    }

    private static func isConnectivityError(_ error: Error) -> Bool {
        guard let u = error as? URLError else { return false }
        switch u.code {
        case .notConnectedToInternet, .timedOut, .cannotConnectToHost,
             .networkConnectionLost, .cannotFindHost, .dnsLookupFailed,
             .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    /// Lightweight, unauthenticated reachability check against Jellyfin's public
    /// info endpoint. ANY HTTP response (even 401/404) means the server answered,
    /// so it's reachable; only a transport error (timeout, cannot-connect) counts
    /// as unreachable. NOTE: a LAN-only server (private 192.168.x.x address) is
    /// genuinely unreachable over cellular — this correctly stays offline there.
    static func serverReachable(base: URL?) async -> Bool {
        guard let base else { return false }
        // Probe the resolved IP for a `.local` host (mDNS doesn't resolve off
        // the home LAN, but the cached IP does over Tailscale).
        let target = JellyfinClient.resolvedURL(base)
        var req = URLRequest(url: target.appendingPathComponent("System/Info/Public"))
        req.timeoutInterval = 6
        req.cachePolicy = .reloadIgnoringLocalCacheData
        // Fresh ephemeral session per probe: no connection pooling, so the probe
        // can't get wedged on a stale connection left over from a network change
        // (the state that previously survived until an app reboot).
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.waitsForConnectivity = false
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (_, resp) = try await session.data(for: req)
            return resp is HTTPURLResponse
        } catch {
            return false
        }
    }
}

/// Pre-fetches the whole library (artists, albums, playlists, track names) into
/// LibraryCache and warms ImageCache with every artist + album cover, so the
/// library/home screens render instantly afterwards. Publishes progress for the
/// onboarding step and the Settings "Update Offline Cache" action.
@MainActor
public final class LibraryPrefetcher: ObservableObject {
    public static let shared = LibraryPrefetcher()

    @Published public private(set) var isRunning = false
    @Published public private(set) var progress: Double = 0   // 0...1
    @Published public private(set) var phase: String = ""

    private static let lastCompletedKey = "bolera.prefetch.lastCompleted"
    public var lastCompleted: Date? {
        let t = UserDefaults.standard.double(forKey: Self.lastCompletedKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    public func run(client: JellyfinClient, auth: AuthManager) async {
        guard !isRunning else { return }
        isRunning = true
        progress = 0
        phase = "Fetching library…"
        defer { isRunning = false }

        // 1. Lists → LibraryCache (the keys the Library/Home views read).
        let artists = (try? await client.artists(limit: 5000)) ?? []
        LibraryCache.shared.write("artists", value: artists)
        let albums = (try? await client.albums(limit: 5000)) ?? []
        LibraryCache.shared.write("albums", value: albums)
        let playlists = (try? await client.playlists()) ?? []
        LibraryCache.shared.write("playlists", value: playlists)

        // 2. Track names (capped flat fetch).
        phase = "Fetching tracks…"
        let tracks = (try? await client.allTracks(limit: 10000)) ?? []
        LibraryCache.shared.write("allTracks", value: tracks)
        progress = 0.1

        // 3. Warm ImageCache with artist + album artwork (the slow part).
        phase = "Caching artwork…"
        let header = ["Authorization": auth.authHeader()]
        // Cache at the EXACT maxWidth this platform's grid/list tiles request.
        // The image URL embeds the size, so a mismatch is a different cache key —
        // the prefetched image never gets reused and tiles re-download on scroll
        // (the "art popping in" seen on macOS, whose tiles ask for 320).
        #if os(macOS)
        let artistW = 320, albumW = 320
        #else
        let artistW = 180, albumW = 400
        #endif
        var urls: [URL] = []
        for a in artists {
            if let u = client.imageURL(for: a.Id, tag: a.ImageTags?["Primary"], maxWidth: artistW) { urls.append(u) }
        }
        for al in albums {
            if let u = client.imageURL(for: al.Id, tag: al.ImageTags?["Primary"], maxWidth: albumW) { urls.append(u) }
        }
        let total = max(1, urls.count)
        var done = 0
        await withTaskGroup(of: Void.self) { group in
            var idx = 0
            func enqueue() {
                while idx < urls.count {
                    let url = urls[idx]; idx += 1
                    group.addTask { _ = await ImageCache.shared.load(url: url, headers: header) }
                    return
                }
            }
            for _ in 0..<8 { enqueue() }            // bound to 8 concurrent fetches
            for await _ in group {
                done += 1
                progress = 0.1 + 0.9 * (Double(done) / Double(total))
                enqueue()
            }
        }
        progress = 1.0
        phase = "Done"
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCompletedKey)
    }
}
