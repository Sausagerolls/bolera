import Foundation
import Combine
#if os(iOS)
import UIKit
import BackgroundTasks
#elseif os(macOS)
import AppKit
#endif

/// Artists the user asked to keep up to date: everything by them was
/// downloaded, and new tracks or albums that appear on the server later are
/// downloaded too. Bolera checks when it opens (at most every few hours),
/// on a timer while the Mac app runs, and on iPhone in the background when
/// iOS allows it.
///
/// Only tracks Bolera hasn't seen before count as new, so a track the user
/// deletes isn't downloaded again.
@MainActor
public final class ArtistWatchStore: ObservableObject {
    public static let shared = ArtistWatchStore()

    public struct Watched: Codable, Identifiable, Hashable, Sendable {
        public let id: String
        public var name: String
        public var imageTag: String?
        /// Every track id seen for this artist.
        var knownTracks: Set<String>
        public var lastChecked: Date?
        /// Tracks queued by the most recent check that found any.
        public var lastFound: Int
        public var lastFoundDate: Date?
    }

    @Published public private(set) var artists: [Watched] = []
    @Published public private(set) var checking = false
    @Published public private(set) var lastCheck: Date?

    static let key = "bolera.downloads.watchedArtists"
    private static let lastCheckKey = "bolera.downloads.watchedArtists.lastCheck"
    public static let backgroundTaskId = "com.giantmushroom.bolera.artistcheck"
    /// Time between automatic checks.
    private static let interval: TimeInterval = 6 * 3600

    private var started = false
    private var timer: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Watched].self, from: data) {
            artists = saved
        }
        lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date
    }

    public func isWatching(_ artistId: String) -> Bool {
        artists.contains { $0.id == artistId }
    }

    /// Start keeping this artist up to date. `knownTracks` are the tracks
    /// that were just downloaded (or queued), so only later ones count as new.
    public func watch(_ artist: BaseItem, knownTracks: Set<String>) {
        let tag = artist.ImageTags?["Primary"]
        if let i = artists.firstIndex(where: { $0.id == artist.Id }) {
            artists[i].knownTracks.formUnion(knownTracks)
            artists[i].lastChecked = Date()
        } else {
            artists.append(Watched(id: artist.Id, name: artist.Name, imageTag: tag,
                                   knownTracks: knownTracks, lastChecked: Date(),
                                   lastFound: 0, lastFoundDate: nil))
            artists.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        save()
        scheduleBackgroundCheck()
    }

    /// Stop downloading new releases for this artist. Its downloads stay.
    public func unwatch(_ artistId: String) {
        artists.removeAll { $0.id == artistId }
        save()
    }

    /// Signed out: the list belongs to the old server.
    public func clear() {
        artists = []
        lastCheck = nil
        UserDefaults.standard.removeObject(forKey: Self.key)
        UserDefaults.standard.removeObject(forKey: Self.lastCheckKey)
    }

    /// Check when the app becomes active (at most every few hours), and on a
    /// timer while it stays open.
    public func start() {
        guard !started else { return }
        started = true
        #if os(iOS)
        let note = UIApplication.didBecomeActiveNotification
        #else
        let note = NSApplication.didBecomeActiveNotification
        #endif
        NotificationCenter.default.addObserver(forName: note, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30 * 60))
                self?.checkIfDue()
            }
        }
        checkIfDue()
    }

    public func checkIfDue() {
        guard !artists.isEmpty else { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < Self.interval { return }
        Task { await checkNow() }
    }

    /// Look for new tracks by every watched artist and download them.
    /// Returns the number of tracks queued.
    @discardableResult
    public func checkNow() async -> Int {
        guard !checking, !artists.isEmpty, !OfflineMode.isOn,
              AuthManager.shared.isAuthenticated,
              let url = AuthManager.shared.serverURL else { return 0 }
        let client = JellyfinClient(baseURL: url, auth: AuthManager.shared)
        checking = true
        defer { checking = false }
        var total = 0
        var anySucceeded = false
        for watched in artists {
            guard let albums = try? await client.albumsForArtist(watched.id, name: watched.name) else { continue }
            anySucceeded = true
            var known = watched.knownTracks
            var found = 0
            for album in albums {
                guard let songs = try? await client.songs(parentId: album.Id) else { continue }
                let fresh = songs.filter { !known.contains($0.Id) }
                guard !fresh.isEmpty else { continue }
                DownloadManager.shared.downloadAlbum(album, tracks: fresh, using: client)
                known.formUnion(fresh.map(\.Id))
                found += fresh.count
            }
            // The artist may have been removed while this ran.
            guard let i = artists.firstIndex(where: { $0.id == watched.id }) else { continue }
            artists[i].knownTracks = known
            artists[i].lastChecked = Date()
            if found > 0 {
                artists[i].lastFound = found
                artists[i].lastFoundDate = Date()
                DebugLog.write("[ArtistWatch] \(watched.name): \(found) new tracks")
            }
            total += found
        }
        if anySucceeded {
            lastCheck = Date()
            UserDefaults.standard.set(lastCheck, forKey: Self.lastCheckKey)
        }
        save()
        return total
    }

    private func save() {
        if let data = try? JSONEncoder().encode(artists) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    // MARK: Background checks (iPhone)

    #if os(iOS)
    /// Call from the app's init, before launch finishes.
    public static func registerBackgroundCheck() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskId, using: .main) { task in
            MainActor.assumeIsolated { shared.runBackgroundCheck(task) }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { shared.scheduleBackgroundCheck() }
        }
    }

    private func runBackgroundCheck(_ task: BGTask) {
        scheduleBackgroundCheck()
        let work = Task { @MainActor in
            let found = await checkNow()
            // Hand new downloads to iOS's background session straight away.
            if found > 0 { DownloadManager.shared.queueAllForBackground() }
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }

    func scheduleBackgroundCheck() {
        guard !artists.isEmpty else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskId)
            return
        }
        let req = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskId)
        req.earliestBeginDate = Date().addingTimeInterval(Self.interval)
        do { try BGTaskScheduler.shared.submit(req) } catch {
            DebugLog.write("[ArtistWatch] couldn't schedule background check: \(error)")
        }
    }
    #else
    func scheduleBackgroundCheck() {}
    #endif
}
