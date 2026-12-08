import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// Byte progress of running downloads, split out of `DownloadManager` so the
/// several-times-a-second updates only redraw progress bars. When they lived on
/// `DownloadManager`, every update redrew every screen observing downloads
/// (Home, Library, album/artist pages, the Downloads list of hundreds of
/// queued tracks), which made the app choppy during a bulk download.
public final class DownloadProgressState: ObservableObject {
    public static let shared = DownloadProgressState()
    @Published public fileprivate(set) var bytes: [String: DownloadManager.Progress] = [:]
}

/// Manages offline downloads of Jellyfin audio files.
/// Tracks are stored under Library/Application Support/Downloads/{itemId}.
public final class DownloadManager: NSObject, ObservableObject {
    public static let shared = DownloadManager()

    public struct Progress: Equatable {
        public let received: Int64
        public let total: Int64
        public var fraction: Double { total > 0 ? Double(received) / Double(total) : 0 }

        public init(received: Int64, total: Int64) {
            self.received = received
            self.total = total
        }
    }

    /// Every track queued or downloading. Changes only when a track is queued,
    /// finishes or fails, so it's cheap to observe; byte progress is in
    /// `DownloadProgressState`. (Values stay zero; kept for API compatibility.)
    @Published public private(set) var inProgress: [String: Progress] = [:]

    /// Tracks downloading right now, in start order (at most `maxConcurrent`;
    /// while the app is in the background the whole queue is handed to iOS).
    public var activeDownloadIds: [String] { Array(activeOrder.prefix(maxConcurrent)) }
    /// Tracks waiting to start.
    public var queuedCount: Int { max(0, inProgress.count - activeDownloadIds.count) }
    private var activeOrder: [String] = []
    @Published public private(set) var completed: Set<String> = []
    @Published public private(set) var metadata: [String: BaseItem] = [:]
    /// Track IDs downloaded individually (single-track download), as opposed to
    /// arriving via a bulk album/artist "Download All". Legacy downloads that
    /// predate this marker are absent here and treated as bulk — so they're
    /// excluded from the individual-only "Tracks" list in CarPlay.
    @Published public private(set) var individualDownloads: Set<String> = []

    /// A playlist the user explicitly downloaded, with its ordered track ids so
    /// it can be browsed/played offline. Bulk operation — member tracks are NOT
    /// marked individual.
    public struct DownloadedPlaylist: Codable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let trackIds: [String]
    }
    @Published public private(set) var downloadedPlaylists: [String: DownloadedPlaylist] = [:]

    /// Album ids the user downloaded as a whole (album "Download All", or via an
    /// artist "Download All"). The Downloaded → Albums list shows only these, so
    /// an album appears when it was deliberately downloaded — not when an odd
    /// track from it happens to be saved individually.
    @Published public private(set) var downloadedAlbums: Set<String> = []

    // MARK: Queue state — main thread only.
    //
    // Tracks are queued and downloaded a few at a time. Starting every task at
    // once (an artist "Download All" can be hundreds of tracks) left most of
    // them waiting for one of the ~6 connections URLSession allows per host
    // until they timed out and were silently dropped, and the per-track
    // metadata/artwork requests and JSON rewrites flooded the main thread.

    /// How many tracks download at the same time.
    private let maxConcurrent = 3
    /// How many times a failed track is retried (sent to the back of the queue).
    private let maxAttempts = 3

    private struct Job {
        let item: BaseItem
        var attempts = 0
    }
    /// Server the queue downloads from. Rebuilt from `AuthManager` when the
    /// app relaunches with downloads still pending.
    private var client: JellyfinClient?
    /// True while the iOS app is in the background. Then the whole queue is
    /// handed to the background session at once, because the app is
    /// suspended and can't start the next track itself.
    private var inBackground = false
    /// Completion handler iOS passes when it wakes the app for finished
    /// background downloads. Called once the session has delivered them.
    private var backgroundCompletion: (() -> Void)?
    /// Tracks waiting for their full metadata and cover art, fetched one at a
    /// time after each download finishes.
    private var enrichQueue: [String] = []
    private var enriching = false
    /// The queue is waiting because downloads reached the user's storage
    /// limit. It carries on when space is freed or the limit is raised.
    @Published public private(set) var pausedForStorage = false
    /// Waiting to start, in order.
    private var queue: [Job] = []
    private var queuedIds = Set<String>()
    /// Downloading now.
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var active: [String: Job] = [:]
    private var persistScheduled = false

    /// id → file on disk, so finding a download doesn't list the whole
    /// Downloads folder. That listing ran once per track on every Downloads
    /// screen redraw (for "Storage Used") and on every row's file lookup; with
    /// hundreds of downloads mid-batch it froze the main thread until iOS
    /// killed the app. Read from any thread, so behind a lock.
    private var fileIndex: [String: URL] = [:]
    private let fileIndexLock = NSLock()
    /// Total size of downloaded audio, recomputed in the background after
    /// downloads change (`refreshBytesOnDisk`).
    @Published public private(set) var bytesOnDisk: Int64 = 0
    private var bytesRefreshScheduled = false
    /// False until the first background size count finishes. The storage
    /// limit can't be checked before then.
    private var bytesKnown = false
    /// Last progress publish per track (delegate queue only), to throttle UI updates.
    private var lastProgressPublish: [String: Date] = [:]
    /// A background session, so iOS keeps downloading while Bolera is
    /// suspended (and finishes tracks already started if the system ends the
    /// app). A default session stopped as soon as the app left the screen.
    private static let sessionId = "com.bolera.downloads"
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionId)
        cfg.isDiscretionary = false
        #if os(iOS)
        cfg.sessionSendsLaunchEvents = true
        #endif
        cfg.allowsCellularAccess = true
        cfg.httpMaximumConnectionsPerHost = maxConcurrent
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private let baseDir: URL = {
        let urls = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        let dir = urls[0].appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Where persisted cover art lives — one `{artworkItemId}.jpg` per album/track
    /// so downloaded music shows artwork offline. A single 600px copy serves every
    /// on-screen size (ImageCache decodes to ≤600px regardless of request width).
    private var artworkDir: URL {
        let d = baseDir.appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private var metadataURL: URL { baseDir.appendingPathComponent("metadata.json") }
    private var individualDownloadsURL: URL { baseDir.appendingPathComponent("individual_downloads.json") }
    private var downloadedPlaylistsURL: URL { baseDir.appendingPathComponent("downloaded_playlists.json") }
    private var downloadedAlbumsURL: URL { baseDir.appendingPathComponent("downloaded_albums.json") }
    /// Tracks queued or downloading, in order, so the queue survives the app
    /// being closed.
    private var pendingURL: URL { baseDir.appendingPathComponent("pending_downloads.json") }

    public override init() {
        super.init()
        scanExistingDownloads()
        restorePending()
        #if canImport(UIKit) && !os(watchOS)
        let nc = NotificationCenter.default
        // Hand the whole queue to iOS while Bolera is still on screen (resign
        // active comes just before backgrounding). Transfers started once the
        // app is already in the background are treated as discretionary, and
        // iOS may hold them back for hours (until charging, on Wi-Fi).
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredBackground() }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.enteredBackground()
                self?.keepAliveBriefly()
            }
        }
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.inBackground = false }
        }
        #endif
        NotificationCenter.default.addObserver(forName: OfflineMode.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
        }
        NotificationCenter.default.addObserver(forName: DownloadSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pausedForStorage = false
                self?.pump()
            }
        }
    }

    /// Call from the app delegate's
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    public func handleBackgroundEvents(identifier: String, completion: @escaping () -> Void) {
        guard identifier == Self.sessionId else { completion(); return }
        onMain {
            self.inBackground = true
            self.backgroundCompletion = completion
            _ = self.session
        }
    }

    /// Reload the saved queue: tracks iOS is still downloading are picked up
    /// again, the rest go back in the queue.
    private func restorePending() {
        guard let data = try? Data(contentsOf: pendingURL),
              let saved = try? JSONDecoder().decode([BaseItem].self, from: data) else { return }
        let items = saved.filter { !completed.contains($0.Id) }
        guard !items.isEmpty else { return }
        for item in items {
            inProgress[item.Id] = Progress(received: 0, total: 0)
            if metadata[item.Id] == nil { metadata[item.Id] = item }
        }
        session.getAllTasks { running in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.resume(items, running: running) }
            }
        }
    }

    @MainActor
    private func resume(_ items: [BaseItem], running: [URLSessionTask]) {
        let byId = Dictionary(items.map { ($0.Id, $0) }, uniquingKeysWith: { a, _ in a })
        var attached = Set<String>()
        for task in running {
            guard let id = task.taskDescription, let item = byId[id] ?? metadata[id],
                  task.state == .running || task.state == .suspended,
                  !completed.contains(id), tasks[id] == nil else { continue }
            tasks[id] = task as? URLSessionDownloadTask
            active[id] = Job(item: item)
            activeOrder.append(id)
            attached.insert(id)
            task.resume()
        }
        for item in items where !attached.contains(item.Id) && !completed.contains(item.Id)
            && tasks[item.Id] == nil && !queuedIds.contains(item.Id) && inProgress[item.Id] != nil {
            queue.append(Job(item: item))
            queuedIds.insert(item.Id)
        }
        DebugLog.write("[Downloads] restored \(attached.count) running, \(queue.count) queued")
        pump()
    }

    @MainActor
    private func currentClient() -> JellyfinClient? {
        if let client { return client }
        guard let url = AuthManager.shared.serverURL else { return nil }
        client = JellyfinClient(baseURL: url, auth: AuthManager.shared)
        return client
    }

    /// The app is about to be suspended: give iOS the whole queue so it keeps
    /// downloading, and save the queue in case the app is closed.
    @MainActor
    private func enteredBackground() {
        inBackground = true
        pump()
        writePending()
    }

    /// Bolera was woken in the background with new downloads: hand them all
    /// to the background session now.
    @MainActor
    public func queueAllForBackground() { enteredBackground() }

    #if os(iOS)
    private var keepAliveTask: UIBackgroundTaskIdentifier = .invalid
    /// A little extra running time after leaving the screen, so files that
    /// just finished are moved into place, artwork saved and the Live
    /// Activity updated before iOS suspends Bolera. Downloads themselves
    /// carry on in the background session either way.
    @MainActor
    private func keepAliveBriefly() {
        guard keepAliveTask == .invalid, !inProgress.isEmpty else { return }
        keepAliveTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            MainActor.assumeIsolated { self?.endKeepAlive() }
        }
        Task { @MainActor [weak self] in
            // Hold on while downloads run, up to the time iOS allows.
            while let self, self.keepAliveTask != .invalid, !self.inProgress.isEmpty,
                  UIApplication.shared.applicationState == .background,
                  UIApplication.shared.backgroundTimeRemaining > 5 {
                try? await Task.sleep(for: .seconds(2))
            }
            self?.endKeepAlive()
        }
    }

    @MainActor
    private func endKeepAlive() {
        guard keepAliveTask != .invalid else { return }
        DownloadActivityController.shared.refresh()
        UIApplication.shared.endBackgroundTask(keepAliveTask)
        keepAliveTask = .invalid
    }
    #else
    private func keepAliveBriefly() {}
    #endif

    // MARK: - Public API

    public func isDownloaded(_ itemId: String) -> Bool { completed.contains(itemId) }

    public func localFileURL(for itemId: String) -> URL? {
        guard isDownloaded(itemId) else { return nil }
        return resolvedFileURL(for: itemId)
    }

    /// Local file URL of the persisted cover art for an artwork id
    /// (`BaseItem.artworkItemId`), or nil if none was saved. Works offline —
    /// no server round-trip. Prefer this over a server image URL for any item
    /// that's been downloaded.
    public func localArtworkURL(forArtworkId artworkId: String) -> URL? {
        let u = artworkDir.appendingPathComponent("\(artworkId).jpg")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    // MARK: - Library sharing (Pro)

    /// Everything downloaded, for serving to another device on the network.
    @MainActor
    public func sharedLibrarySnapshot() -> (tracks: [BaseItem], albums: [String], playlists: [DownloadedPlaylist]) {
        let tracks = completed.compactMap { metadata[$0] }
        return (tracks, Array(downloadedAlbums), Array(downloadedPlaylists.values))
    }

    /// Adds a track received from another device as a download. `file` is
    /// moved into the Downloads folder. Returns false if it couldn't be saved.
    @MainActor
    @discardableResult
    public func importDownload(_ item: BaseItem, file: URL, ext: String) -> Bool {
        let id = item.Id
        let safeExt = ext.isEmpty ? (Self.detectAudioExtension(at: file) ?? "audio") : ext
        let dest = baseDir.appendingPathComponent("\(id).\(safeExt)")
        if let old = resolvedFileURL(for: id), old != dest { try? FileManager.default.removeItem(at: old) }
        try? FileManager.default.removeItem(at: dest)
        do { try FileManager.default.moveItem(at: file, to: dest) } catch {
            DebugLog.write("[Share] import \(id) failed: \(error.localizedDescription)")
            return false
        }
        setIndexedFile(dest, for: id)
        completed.insert(id)
        metadata[id] = item
        individualDownloads.insert(id)
        schedulePersist()
        persistIndividualDownloads()
        refreshBytesOnDisk()
        return true
    }

    /// Saves cover art received from another device (keyed like `cacheArtwork`).
    public func importArtwork(_ data: Data, artworkId: String) {
        guard !artworkId.isEmpty, !artworkId.contains("/"), !data.isEmpty else { return }
        try? data.write(to: artworkDir.appendingPathComponent("\(artworkId).jpg"), options: .atomic)
    }

    /// Fetch and persist `item`'s primary artwork next to the audio so it
    /// renders offline. Keyed by `artworkItemId` (the album id for most tracks),
    /// so every track of an album shares one file and the fetch dedups.
    func cacheArtwork(for item: BaseItem, using client: JellyfinClient) async {
        let artId = item.artworkItemId
        let dest = artworkDir.appendingPathComponent("\(artId).jpg")
        if FileManager.default.fileExists(atPath: dest.path) || OfflineMode.isOn { return }
        guard let url = client.imageURL(for: artId, tag: item.artworkTag, maxWidth: 600) else { return }
        var req = URLRequest(url: url)
        req.setValue(AuthManager.shared.authHeader(), forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return }
        try? data.write(to: dest, options: .atomic)
    }

    /// Backfill cover art for any completed download missing its art file —
    /// covers downloads made before art persistence existed. Requires network;
    /// a no-op offline.
    public func cacheMissingArtwork(using client: JellyfinClient) async {
        let items: [BaseItem] = await MainActor.run {
            completed.compactMap { metadata[$0] }
        }
        for item in items {
            if localArtworkURL(forArtworkId: item.artworkItemId) == nil {
                await cacheArtwork(for: item, using: client)
            }
        }
    }

    /// Queue `item` for download. Safe to call for hundreds of tracks at once:
    /// only `maxConcurrent` download at a time and the rest wait in order.
    public func download(_ item: BaseItem, using client: JellyfinClient, individual: Bool = false) {
        onMain { self.enqueue(item, client: client, individual: individual) }
    }

    private func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated(work) } else { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
    }

    @MainActor
    private func enqueue(_ item: BaseItem, client: JellyfinClient, individual: Bool) {
        let id = item.Id
        if individual, !individualDownloads.contains(id) {
            individualDownloads.insert(id)
            persistIndividualDownloads()
        }
        self.client = client
        guard !completed.contains(id), tasks[id] == nil, !queuedIds.contains(id) else { return }
        queue.append(Job(item: item))
        queuedIds.insert(id)
        inProgress[id] = Progress(received: 0, total: 0)
        if metadata[id] == nil { metadata[id] = item }
        schedulePersist()
        pump()
    }

    /// Start queued downloads until `maxConcurrent` are running (all of them
    /// while in the background; the session still runs only a few at a time).
    @MainActor
    private func pump() {
        // Offline Mode: keep the queue, start nothing until it's turned off.
        guard !OfflineMode.isOn, currentClient() != nil else { return }
        let limit = inBackground ? Int.max : maxConcurrent
        let cap = DownloadSettings.maxBytes
        // Wait for the first size count; `refreshBytesOnDisk` pumps again.
        if cap > 0, !bytesKnown { return }
        // Space already used plus what the running downloads will add.
        var planned = bytesOnDisk + active.values.reduce(Int64(0)) { $0 + estimatedBytes($1.item) }
        while tasks.count < limit, !queue.isEmpty {
            if cap > 0 {
                let next = estimatedBytes(queue[0].item)
                if planned + next > cap {
                    if !pausedForStorage {
                        pausedForStorage = true
                        DebugLog.write("[Downloads] paused at storage limit (\(bytesOnDisk) of \(cap) bytes)")
                    }
                    break
                }
                planned += next
            }
            let job = queue.removeFirst()
            queuedIds.remove(job.item.Id)
            start(job)
        }
        if queue.isEmpty { pausedForStorage = false }
    }

    /// Rough size of a track at the download quality, for the storage limit.
    /// "Original" assumes ~1000 kbps (typical FLAC), so the limit is reached a
    /// little early on a lossy library rather than overshot on a lossless one.
    private func estimatedBytes(_ item: BaseItem) -> Int64 {
        let q = DownloadSettings.quality
        let kbps = q == StreamQuality.original ? 1000 : q
        let seconds = max(item.durationSeconds, 60)
        return Int64(seconds * Double(kbps) * 1000 / 8)
    }

    @MainActor
    private func start(_ job: Job) {
        let id = job.item.Id
        guard !completed.contains(id) else { inProgress.removeValue(forKey: id); return }
        guard let client = currentClient() else { return }
        // Send the auth header too, not only `api_key`: a capped download
        // goes through `universal`, which the server answered with HTTP 401
        // when the query key alone was sent (1.4.6 build 70).
        var request = URLRequest(url: client.downloadURL(for: id, maxKbps: DownloadSettings.quality))
        request.setValue(AuthManager.shared.authHeader(), forHTTPHeaderField: "Authorization")
        let task = session.downloadTask(with: request)
        task.taskDescription = id
        tasks[id] = task
        active[id] = job
        activeOrder.append(id)
        task.resume()
    }

    /// Enrich stored metadata with the full BaseItem (Genres, Overview, etc.;
    /// most list queries don't request these) and save the cover art so the
    /// track shows artwork offline. One track at a time, so a batch finishing
    /// together doesn't fire hundreds of requests.
    @MainActor
    private func enrich(_ id: String) {
        enrichQueue.append(id)
        guard !enriching else { return }
        enriching = true
        Task { @MainActor in
            while !self.enrichQueue.isEmpty {
                let id = self.enrichQueue.removeFirst()
                guard let client = self.currentClient(), let item = self.metadata[id] else { continue }
                let enriched = try? await client.item(id)
                if let enriched {
                    self.metadata[id] = enriched
                    self.schedulePersist()
                }
                await self.cacheArtwork(for: enriched ?? item, using: client)
            }
            self.enriching = false
        }
    }

    /// A running download finished (`succeeded`) or failed. Failures retry from
    /// the back of the queue up to `maxAttempts`; cancellations don't.
    @MainActor
    private func finish(_ id: String, succeeded: Bool, cancelled: Bool = false) {
        tasks.removeValue(forKey: id)
        let job = active.removeValue(forKey: id)
        activeOrder.removeAll { $0 == id }
        DownloadProgressState.shared.bytes.removeValue(forKey: id)
        if succeeded {
            completed.insert(id)
            inProgress.removeValue(forKey: id)
            schedulePersist()
            refreshBytesOnDisk()
            enrich(id)
        } else if !cancelled, var job, job.attempts + 1 < maxAttempts {
            job.attempts += 1
            queue.append(job)
            queuedIds.insert(id)
            inProgress[id] = Progress(received: 0, total: 0)
            DebugLog.write("[Downloads] '\(job.item.Name)' failed — retry \(job.attempts)/\(maxAttempts - 1)")
        } else {
            inProgress.removeValue(forKey: id)
            if !cancelled { DebugLog.write("[Downloads] '\(job?.item.Name ?? id)' failed — giving up") }
            schedulePersist()
        }
        pump()
    }

    /// Coalesces metadata.json and queue writes: a bulk download changes
    /// metadata for every track, and rewriting the whole file each time froze
    /// the UI.
    @MainActor
    private func schedulePersist() {
        guard !persistScheduled else { return }
        persistScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.persistScheduled = false
            let snapshot = self.metadata
            let url = self.metadataURL
            let pending = self.pendingItems
            let pendingURL = self.pendingURL
            DispatchQueue.global(qos: .utility).async {
                if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
                if let data = try? JSONEncoder().encode(pending) { try? data.write(to: pendingURL, options: .atomic) }
            }
        }
    }

    /// Running then queued tracks, in order.
    @MainActor
    private var pendingItems: [BaseItem] {
        activeOrder.compactMap { active[$0]?.item } + queue.map(\.item)
    }

    /// Saves the queue now (the app may be closed before a debounced write).
    @MainActor
    private func writePending() {
        if let data = try? JSONEncoder().encode(pendingItems) { try? data.write(to: pendingURL, options: .atomic) }
    }

    /// Download every track of a playlist (bulk — NOT marked individual) and
    /// record the playlist + its ordered track ids so it can be browsed and
    /// played offline (e.g. CarPlay → Downloaded Music → Playlists). Calling
    /// again refreshes the stored name/order even if all tracks already exist.
    public func downloadPlaylist(_ playlist: BaseItem, tracks: [BaseItem], using client: JellyfinClient) {
        let entry = DownloadedPlaylist(id: playlist.Id,
                                       name: playlist.Name,
                                       trackIds: tracks.map { $0.Id })
        Task { @MainActor in
            self.downloadedPlaylists[playlist.Id] = entry
            self.persistDownloadedPlaylists()
        }
        for track in tracks where !isDownloaded(track.Id) {
            download(track, using: client, individual: false)
        }
    }

    /// Best-effort backfill of album provenance for downloads made before album
    /// tracking existed (or via paths that don't record it). For each album that
    /// has downloaded tracks but isn't yet marked whole-downloaded, fetch its
    /// full track list and record it only if EVERY track is on disk — so partial
    /// (odd-track) downloads stay out of the Albums list. Requires network; a
    /// no-op offline.
    public func backfillDownloadedAlbums(using client: JellyfinClient) async {
        let (candidates, have): (Set<String>, Set<String>) = await MainActor.run {
            var ids = Set<String>()
            for id in completed {
                if let aid = metadata[id]?.AlbumId, !aid.isEmpty, !downloadedAlbums.contains(aid) {
                    ids.insert(aid)
                }
            }
            return (ids, completed)
        }
        guard !candidates.isEmpty else { return }
        for albumId in candidates {
            guard let tracks = try? await client.songs(parentId: albumId), !tracks.isEmpty else { continue }
            guard tracks.allSatisfy({ have.contains($0.Id) }) else { continue }
            await MainActor.run {
                self.downloadedAlbums.insert(albumId)
                self.persistDownloadedAlbums()
            }
        }
    }

    /// Record an album as downloaded-as-a-whole and download its tracks (bulk —
    /// not individual). The Downloaded → Albums list keys off this set.
    public func downloadAlbum(_ album: BaseItem, tracks: [BaseItem], using client: JellyfinClient) {
        Task { @MainActor in
            self.downloadedAlbums.insert(album.Id)
            self.persistDownloadedAlbums()
        }
        for track in tracks where !isDownloaded(track.Id) {
            download(track, using: client, individual: false)
        }
    }

    /// Re-fetch full BaseItem for every downloaded track whose stored
    /// metadata is missing Genres. Use from views that depend on those
    /// fields (e.g. Downloads → Genres tab) to back-fill legacy downloads.
    public func backfillMissingMetadata(using client: JellyfinClient) async {
        let stale = await MainActor.run {
            self.completed.filter { (self.metadata[$0]?.Genres ?? []).isEmpty }
        }
        for id in stale {
            guard let full = try? await client.item(id) else { continue }
            await MainActor.run {
                self.metadata[id] = full
                self.persistMetadata()
            }
        }
    }

    public func cancel(_ itemId: String) {
        onMain {
            if self.queuedIds.remove(itemId) != nil {
                self.queue.removeAll { $0.item.Id == itemId }
                self.inProgress.removeValue(forKey: itemId)
                self.schedulePersist()
            }
            if let task = self.tasks[itemId] {
                task.cancel()
                self.finish(itemId, succeeded: false, cancelled: true)
            }
        }
    }

    /// Cancel every queued and running download.
    public func cancelAll() {
        onMain {
            for id in self.queuedIds { self.inProgress.removeValue(forKey: id) }
            self.queue.removeAll()
            self.pausedForStorage = false
            self.queuedIds.removeAll()
            for (id, task) in self.tasks {
                task.cancel()
                self.finish(id, succeeded: false, cancelled: true)
            }
            self.writePending()
        }
    }

    public func delete(_ itemId: String) {
        if let url = resolvedFileURL(for: itemId) {
            try? FileManager.default.removeItem(at: url)
        }
        setIndexedFile(nil, for: itemId)
        refreshBytesOnDisk()
        Task { @MainActor in
            self.completed.remove(itemId)
            self.metadata.removeValue(forKey: itemId)
            self.individualDownloads.remove(itemId)
            self.persistMetadata()
            self.persistIndividualDownloads()
        }
    }

    public func deleteAll() {
        for id in completed {
            if let url = resolvedFileURL(for: id) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        fileIndexLock.withLock { fileIndex.removeAll() }
        refreshBytesOnDisk()
        Task { @MainActor in
            self.completed.removeAll()
            self.metadata.removeAll()
            self.individualDownloads.removeAll()
            self.downloadedPlaylists.removeAll()
            self.downloadedAlbums.removeAll()
            self.persistMetadata()
            self.persistIndividualDownloads()
            self.persistDownloadedPlaylists()
            self.persistDownloadedAlbums()
        }
    }

    /// Remove a downloaded playlist: drop the playlist record and delete its
    /// track files — but KEEP any track that's still referenced by an
    /// individual download or by another downloaded playlist, so unrelated
    /// downloads aren't collaterally removed.
    public func removeDownloadedPlaylist(_ playlistId: String) {
        guard let p = downloadedPlaylists[playlistId] else { return }
        let keep = individualDownloads.union(
            downloadedPlaylists.values
                .filter { $0.id != playlistId }
                .flatMap { $0.trackIds }
        )
        for tid in p.trackIds where !keep.contains(tid) {
            delete(tid)
        }
        Task { @MainActor in
            self.downloadedPlaylists.removeValue(forKey: playlistId)
            self.persistDownloadedPlaylists()
        }
    }

    /// Size of all downloaded audio. Cached — see `bytesOnDisk`.
    public func totalBytesOnDisk() -> Int64 { bytesOnDisk }

    // MARK: - Downloaded content accessors (CarPlay)
    //
    // These return real stored track `BaseItem`s (or one representative track
    // per artist/album), so callers reuse the same artwork / row helpers they
    // use for live library data — no synthetic objects needed.

    /// One representative downloaded track per artist, sorted by artist name.
    public func downloadedArtistReps() -> [BaseItem] {
        var byArtist: [String: BaseItem] = [:]
        for id in completed {
            guard let t = metadata[id] else { continue }
            let name = t.primaryArtistName
            guard !name.isEmpty, byArtist[name] == nil else { continue }
            byArtist[name] = t
        }
        return byArtist.values.sorted {
            $0.primaryArtistName.localizedCaseInsensitiveCompare($1.primaryArtistName) == .orderedAscending
        }
    }

    /// One representative downloaded track per album (keyed by AlbumId), sorted by
    /// album name. Only albums downloaded as a whole (in `downloadedAlbums`) — not
    /// albums where just an odd track is downloaded individually.
    public func downloadedAlbumReps() -> [BaseItem] {
        var byAlbum: [String: BaseItem] = [:]
        for id in completed {
            guard let t = metadata[id], let albumId = t.AlbumId, !albumId.isEmpty,
                  downloadedAlbums.contains(albumId) else { continue }
            if byAlbum[albumId] == nil { byAlbum[albumId] = t }
        }
        return byAlbum.values.sorted {
            ($0.Album ?? $0.Name).localizedCaseInsensitiveCompare($1.Album ?? $1.Name) == .orderedAscending
        }
    }

    /// One representative downloaded track per album for a single artist — again
    /// only fully-downloaded albums.
    public func downloadedAlbumReps(forArtist artistName: String) -> [BaseItem] {
        var byAlbum: [String: BaseItem] = [:]
        for id in completed {
            guard let t = metadata[id], t.primaryArtistName == artistName,
                  let albumId = t.AlbumId, !albumId.isEmpty,
                  downloadedAlbums.contains(albumId) else { continue }
            if byAlbum[albumId] == nil { byAlbum[albumId] = t }
        }
        return byAlbum.values.sorted {
            ($0.Album ?? $0.Name).localizedCaseInsensitiveCompare($1.Album ?? $1.Name) == .orderedAscending
        }
    }

    /// Downloaded tracks for an artist, ordered album → disc → track for sensible queue playback.
    public func downloadedTracks(forArtist artistName: String) -> [BaseItem] {
        completed.compactMap { metadata[$0] }
            .filter { $0.primaryArtistName == artistName }
            .sorted {
                ($0.Album ?? "", $0.ParentIndexNumber ?? 0, $0.IndexNumber ?? 0)
                    < ($1.Album ?? "", $1.ParentIndexNumber ?? 0, $1.IndexNumber ?? 0)
            }
    }

    /// Downloaded tracks for an artist that are NOT part of a fully-downloaded
    /// album — the "odd" tracks (individual single downloads, playlist tracks).
    /// Album-whole tracks are reachable via the artist's downloaded albums.
    public func looseDownloadedTracks(forArtist artistName: String) -> [BaseItem] {
        completed.compactMap { metadata[$0] }
            .filter { t in
                t.primaryArtistName == artistName &&
                !(t.AlbumId.map { downloadedAlbums.contains($0) } ?? false)
            }
            .sorted {
                ($0.Album ?? "", $0.IndexNumber ?? 0) < ($1.Album ?? "", $1.IndexNumber ?? 0)
            }
    }

    /// Downloaded tracks for one album (by AlbumId), in disc/track order.
    public func downloadedTracks(forAlbumId albumId: String) -> [BaseItem] {
        completed.compactMap { metadata[$0] }
            .filter { $0.AlbumId == albumId }
            .sorted {
                ($0.ParentIndexNumber ?? 0, $0.IndexNumber ?? 0)
                    < ($1.ParentIndexNumber ?? 0, $1.IndexNumber ?? 0)
            }
    }

    /// ONLY individually-downloaded tracks (excludes bulk album/artist downloads).
    public func individuallyDownloadedTracks() -> [BaseItem] {
        individualDownloads.compactMap { metadata[$0] }
            .sorted {
                ($0.primaryArtistName, $0.Album ?? "", $0.IndexNumber ?? 0)
                    < ($1.primaryArtistName, $1.Album ?? "", $1.IndexNumber ?? 0)
            }
    }

    /// Every downloaded track, sorted artist → album → disc → track.
    public func allDownloadedTracks() -> [BaseItem] {
        completed.compactMap { metadata[$0] }
            .sorted {
                ($0.primaryArtistName, $0.Album ?? "", $0.ParentIndexNumber ?? 0, $0.IndexNumber ?? 0)
                    < ($1.primaryArtistName, $1.Album ?? "", $1.ParentIndexNumber ?? 0, $1.IndexNumber ?? 0)
            }
    }

    // MARK: Recently played (offline Home)

    private static let recentPlaysKey = "bolera.downloads.recentPlays"
    /// Track ids this device played, newest first. Recorded online and
    /// offline, so the offline Home screen can show what you listened to last.
    @Published public private(set) var recentPlays: [String] =
        UserDefaults.standard.stringArray(forKey: DownloadManager.recentPlaysKey) ?? []

    public func notePlayed(_ itemId: String) {
        onMain {
            guard self.recentPlays.first != itemId else { return }
            var r = self.recentPlays.filter { $0 != itemId }
            r.insert(itemId, at: 0)
            self.recentPlays = Array(r.prefix(60))
            UserDefaults.standard.set(self.recentPlays, forKey: Self.recentPlaysKey)
        }
    }

    /// Downloaded playlists that still have at least one downloaded track, by name.
    public func downloadedPlaylistList() -> [DownloadedPlaylist] {
        downloadedPlaylists.values
            .filter { p in p.trackIds.contains { completed.contains($0) } }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Downloaded tracks for a playlist, in playlist order, filtered to what's still on disk.
    public func downloadedTracks(forPlaylist playlistId: String) -> [BaseItem] {
        guard let p = downloadedPlaylists[playlistId] else { return [] }
        return p.trackIds.compactMap { completed.contains($0) ? metadata[$0] : nil }
    }

    // MARK: - Internals

    /// Default download path before the container is known. Kept for
    /// backwards-compat with files saved by previous Bolera versions.
    private func legacyFileURL(for itemId: String) -> URL {
        baseDir.appendingPathComponent("\(itemId).audio")
    }

    /// Locate the on-disk file for an id, regardless of extension. Renames
    /// legacy `.audio` files to their detected container extension so
    /// AVFoundation can play them.
    private func resolvedFileURL(for itemId: String) -> URL? {
        if let url = fileIndexLock.withLock({ fileIndex[itemId] }) {
            if url.pathExtension != "audio" { return url }
            // Legacy file — sniff and rename so AVFoundation can open it.
            if let renamed = renameByDetectedContainer(at: url, itemId: itemId) {
                setIndexedFile(renamed, for: itemId)
                return renamed
            }
            return url
        }
        // Not indexed (shouldn't happen): fall back to listing the folder once.
        let prefix = "\(itemId)."
        let existing = (try? FileManager.default.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: nil)) ?? []
        guard let url = existing.first(where: { $0.lastPathComponent.hasPrefix(prefix) }) else { return nil }
        setIndexedFile(url, for: itemId)
        return url.pathExtension == "audio" ? resolvedFileURL(for: itemId) : url
    }

    private func setIndexedFile(_ url: URL?, for itemId: String) {
        fileIndexLock.withLock { fileIndex[itemId] = url }
    }

    /// Recompute `bytesOnDisk` off the main thread, at most every few seconds.
    private func refreshBytesOnDisk() {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.refreshBytesOnDisk() }; return }
        guard !bytesRefreshScheduled else { return }
        bytesRefreshScheduled = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            let urls = self.fileIndexLock.withLock { Array(self.fileIndex.values) }
            let total = urls.reduce(Int64(0)) { sum, url in
                sum + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init) ?? 0)
            }
            DispatchQueue.main.async {
                self.bytesRefreshScheduled = false
                let freed = total < self.bytesOnDisk
                let first = !self.bytesKnown
                self.bytesKnown = true
                if self.bytesOnDisk != total { self.bytesOnDisk = total }
                if first { MainActor.assumeIsolated { self.pump() } }
                // Space was freed: a queue paused at the storage limit may fit now.
                if freed, self.pausedForStorage {
                    self.pausedForStorage = false
                    MainActor.assumeIsolated { self.pump() }
                }
            }
        }
    }

    /// Read magic bytes from the file at `url` and rename to the proper
    /// audio extension. Returns the new URL on success.
    @discardableResult
    private func renameByDetectedContainer(at url: URL, itemId: String) -> URL? {
        guard let ext = Self.detectAudioExtension(at: url) else { return nil }
        let newURL = baseDir.appendingPathComponent("\(itemId).\(ext)")
        try? FileManager.default.removeItem(at: newURL)
        do {
            try FileManager.default.moveItem(at: url, to: newURL)
            return newURL
        } catch {
            return nil
        }
    }

    /// Sniff the first bytes of an audio file to determine its container.
    static func detectAudioExtension(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        let bytes = [UInt8](head)
        // ID3 tag or MPEG audio sync word → mp3
        if bytes.count >= 3, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xFF, (bytes[1] & 0xE0) == 0xE0 { return "mp3" }
        // ISO BMFF (mp4/m4a): bytes 4-7 == 'ftyp'
        if bytes.count >= 8,
           bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            // brand at bytes 8-11 → distinguish m4a vs mp4
            if bytes.count >= 12, bytes[8] == 0x4D, bytes[9] == 0x34, bytes[10] == 0x41 {
                return "m4a"   // M4A_
            }
            return "m4a"       // generic ISO BMFF audio — m4a is widely accepted
        }
        // FLAC
        if bytes.count >= 4, bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 {
            return "flac"
        }
        // Ogg
        if bytes.count >= 4, bytes[0] == 0x4F, bytes[1] == 0x67, bytes[2] == 0x67, bytes[3] == 0x53 {
            return "ogg"
        }
        // RIFF / WAV
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x41, bytes[10] == 0x56, bytes[11] == 0x45 {
            return "wav"
        }
        // AIFF
        if bytes.count >= 12,
           bytes[0] == 0x46, bytes[1] == 0x4F, bytes[2] == 0x52, bytes[3] == 0x4D,
           bytes[8] == 0x41, bytes[9] == 0x49, bytes[10] == 0x46, bytes[11] == 0x46 {
            return "aiff"
        }
        return nil
    }

    private func scanExistingDownloads() {
        let existing = (try? FileManager.default.contentsOfDirectory(
            at: baseDir, includingPropertiesForKeys: nil)) ?? []
        // Any file under baseDir whose name is `{id}.{anyext}` counts as
        // downloaded — covers both legacy `.audio` and renamed files.
        let audioExts: Set<String> = ["audio", "mp3", "m4a", "mp4", "flac", "ogg", "wav", "aiff", "aac", "opus"]
        var index: [String: URL] = [:]
        for url in existing where audioExts.contains(url.pathExtension.lowercased()) {
            index[url.deletingPathExtension().lastPathComponent] = url
        }
        fileIndexLock.withLock { fileIndex = index }
        completed = Set(index.keys)
        refreshBytesOnDisk()
        if let data = try? Data(contentsOf: metadataURL),
           let saved = try? JSONDecoder().decode([String: BaseItem].self, from: data) {
            metadata = saved.filter { completed.contains($0.key) }
        }
        if let data = try? Data(contentsOf: individualDownloadsURL),
           let saved = try? JSONDecoder().decode([String].self, from: data) {
            individualDownloads = Set(saved.filter { completed.contains($0) })
        }
        if let data = try? Data(contentsOf: downloadedPlaylistsURL),
           let saved = try? JSONDecoder().decode([String: DownloadedPlaylist].self, from: data) {
            downloadedPlaylists = saved
        }
        if let data = try? Data(contentsOf: downloadedAlbumsURL),
           let saved = try? JSONDecoder().decode([String].self, from: data) {
            downloadedAlbums = Set(saved)
        }
    }

    @MainActor
    private func persistMetadata() {
        if let data = try? JSONEncoder().encode(metadata) {
            try? data.write(to: metadataURL)
        }
    }

    @MainActor
    private func persistIndividualDownloads() {
        if let data = try? JSONEncoder().encode(Array(individualDownloads)) {
            try? data.write(to: individualDownloadsURL)
        }
    }

    @MainActor
    private func persistDownloadedPlaylists() {
        if let data = try? JSONEncoder().encode(downloadedPlaylists) {
            try? data.write(to: downloadedPlaylistsURL)
        }
    }

    @MainActor
    private func persistDownloadedAlbums() {
        if let data = try? JSONEncoder().encode(Array(downloadedAlbums)) {
            try? data.write(to: downloadedAlbumsURL)
        }
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = downloadTask.taskDescription else { return }
        lastProgressPublish.removeValue(forKey: id)
        // An error page (401, 404, 500…) also arrives here as a "finished"
        // download. Don't save it as a track — treat it as a failure.
        let http = downloadTask.response as? HTTPURLResponse
        if let code = http?.statusCode, !(200..<300).contains(code) {
            DebugLog.write("[Downloads] \(id) HTTP \(code)")
            DispatchQueue.main.async { self.finish(id, succeeded: false) }
            return
        }
        // Pick extension from Content-Type when possible, else sniff bytes
        // after the move. Falls back to `.audio` so something is on disk
        // even when both detection paths miss.
        var ext = "audio"
        if let mime = http?
            .value(forHTTPHeaderField: "Content-Type")?
            .components(separatedBy: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased() {
            switch mime {
            case "audio/mpeg", "audio/mp3":           ext = "mp3"
            case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/aac": ext = "m4a"
            case "audio/flac", "audio/x-flac":        ext = "flac"
            case "audio/ogg", "application/ogg":      ext = "ogg"
            case "audio/wav", "audio/x-wav":          ext = "wav"
            case "audio/aiff", "audio/x-aiff":        ext = "aiff"
            default: break
            }
        }
        var dest = baseDir.appendingPathComponent("\(id).\(ext)")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            // If Content-Type was missing or unrecognized, sniff now.
            if ext == "audio",
               let sniffed = Self.detectAudioExtension(at: dest) {
                let renamed = baseDir.appendingPathComponent("\(id).\(sniffed)")
                try? FileManager.default.removeItem(at: renamed)
                if (try? FileManager.default.moveItem(at: dest, to: renamed)) != nil {
                    dest = renamed
                }
            }
        } catch {
            DebugLog.write("[Downloads] \(id) move failed: \(error.localizedDescription)")
            DispatchQueue.main.async { self.finish(id, succeeded: false) }
            return
        }
        setIndexedFile(dest, for: id)
        let size = Int64((try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0)
        DispatchQueue.main.async {
            // Count the file now; the debounced total catches up later.
            self.bytesOnDisk += size
            self.finish(id, succeeded: true)
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = downloadTask.taskDescription else { return }
        // Publish at most ~3×/s per track: every progress change redraws every
        // view observing downloads.
        let now = Date()
        if let last = lastProgressPublish[id], now.timeIntervalSince(last) < 0.3 { return }
        lastProgressPublish[id] = now
        DispatchQueue.main.async {
            guard self.tasks[id] != nil else { return }
            DownloadProgressState.shared.bytes[id] = Progress(received: totalBytesWritten, total: totalBytesExpectedToWrite)
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.writePending()
                #if os(iOS)
                // Every download finished while Bolera was suspended.
                DownloadActivityController.shared.refresh()
                #endif
            }
            // A moment for the Live Activity update to go out before iOS
            // suspends Bolera again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.backgroundCompletion?()
                self.backgroundCompletion = nil
            }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription, let error else { return }
        lastProgressPublish.removeValue(forKey: id)
        let cancelled = (error as? URLError)?.code == .cancelled
        if !cancelled { DebugLog.write("[Downloads] \(id) error: \(error.localizedDescription)") }
        DispatchQueue.main.async {
            // cancel() already finished it; only act if it's still running.
            guard self.tasks[id] != nil else { return }
            self.finish(id, succeeded: false, cancelled: cancelled)
        }
    }
}
