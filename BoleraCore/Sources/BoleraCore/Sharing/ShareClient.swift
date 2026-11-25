#if os(iOS)
import Foundation
import Network
import Combine

/// iPhone side of library sharing: finds a Mac sharing its library on the
/// local network, loads that library, gives the player URLs for its tracks,
/// and copies this phone's downloads to the Mac.
@MainActor
public final class ShareClient: ObservableObject {
    public static let shared = ShareClient()

    public enum State: Equatable {
        case idle
        /// Looking for a Mac.
        case searching
        /// A Mac is sharing but this phone doesn't have the iCloud key yet.
        case needsKey(name: String)
        case connected(name: String)
        case failed(String)
    }

    @Published public private(set) var state: State = .idle
    @Published public private(set) var library: LibraryShare.Library? {
        didSet { libraryIds = Set(library?.tracks.map(\.Id) ?? []) }
    }
    /// Track ids in `library`, for fast lookups.
    private var libraryIds = Set<String>()

    // Copy to Mac
    @Published public private(set) var copying = false
    @Published public private(set) var copyDone = 0
    @Published public private(set) var copyTotal = 0
    @Published public private(set) var copyCurrent: String?
    @Published public private(set) var copyFailed = 0

    /// http://host:port of the Mac, once resolved.
    private var base: URL?
    private var browser: NWBrowser?
    private var resolver: NWConnection?
    private var resolvingName: String?
    private var copyTask: Task<Void, Never>?
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private init() {
        CloudKVS.addObserver(self, selector: #selector(cloudChanged))
    }

    @objc private nonisolated func cloudChanged(_ note: Notification) {
        Task { @MainActor in
            if case .needsKey = self.state { await self.loadLibrary() }
        }
    }

    public var isConnected: Bool { if case .connected = state { return true } else { return false } }
    public var macName: String? {
        switch state {
        case .connected(let n), .needsKey(let n): return n
        default: return nil
        }
    }

    // MARK: Discovery

    /// Start looking for a Mac (when the app is active and the user is Pro).
    public func start() {
        guard browser == nil else { return }
        if state == .idle { state = .searching }
        let b = NWBrowser(for: .bonjour(type: LibraryShare.serviceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.resultsChanged(results) }
        }
        b.stateUpdateHandler = { [weak self] st in
            if case .failed(let e) = st {
                Task { @MainActor in
                    DebugLog.write("[Share] browse failed: \(e)")
                    self?.state = .failed(e.localizedDescription)
                    self?.browser?.cancel()
                    self?.browser = nil
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    /// Stop looking. `forget` also drops the Mac (no longer Pro); without it
    /// the Mac is kept so tracks already queued from it keep playing while
    /// the app is in the background.
    public func stop(forget: Bool = false) {
        browser?.cancel(); browser = nil
        resolver?.cancel(); resolver = nil
        guard forget, !copying else { return }
        base = nil
        resolvingName = nil
        library = nil
        state = .idle
    }

    /// Reload the Mac's library (pull to refresh).
    public func refresh() async { await loadLibrary() }

    private func resultsChanged(_ results: Set<NWBrowser.Result>) {
        guard let result = results.first(where: { if case .service = $0.endpoint { return true } else { return false } }),
              case .service(let name, _, _, _) = result.endpoint else {
            if !copying {
                base = nil; library = nil
                state = .searching
            }
            return
        }
        guard name != resolvingName || base == nil else { return }
        resolve(result.endpoint, name: name)
    }

    /// Turns the Bonjour service into an IPv4 address and port.
    private func resolve(_ endpoint: NWEndpoint, name: String) {
        resolver?.cancel()
        resolvingName = name
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let c = NWConnection(to: endpoint, using: params)
        c.stateUpdateHandler = { [weak self] st in
            Task { @MainActor in
                guard let self else { return }
                switch st {
                case .ready:
                    if case .hostPort(let host, let port) = c.currentPath?.remoteEndpoint {
                        var h = "\(host)"
                        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }
                        if h.contains(":") { h = "[\(h)]" }
                        self.base = URL(string: "http://\(h):\(port.rawValue)")
                        DebugLog.write("[Share] found '\(name)'")
                        c.cancel()
                        await self.loadLibrary()
                    }
                case .failed(let e):
                    DebugLog.write("[Share] resolve failed: \(e)")
                    self.state = .failed(e.localizedDescription)
                default: break
                }
            }
        }
        c.start(queue: .main)
        resolver = c
    }

    private func loadLibrary() async {
        guard let base, let name = resolvingName else { return }
        guard let key = LibraryShare.key else { state = .needsKey(name: name); return }
        var req = URLRequest(url: base.appendingPathComponent("v1/library"))
        req.setValue(key, forHTTPHeaderField: LibraryShare.keyHeader)
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { state = .needsKey(name: name); return }
            guard code == 200 else { state = .failed("The Mac answered \(code)."); return }
            library = try JSONDecoder().decode(LibraryShare.Library.self, from: data)
            state = .connected(name: library?.name ?? name)
            DebugLog.write("[Share] loaded \(library?.tracks.count ?? 0) tracks from '\(name)'")
        } catch {
            DebugLog.write("[Share] library load failed: \(error.localizedDescription)")
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: Playback

    /// Player URL for a track in the Mac's library (the key rides in the
    /// query because AVPlayer requests can't be given per-request headers
    /// here without the Jellyfin ones).
    public func remoteURL(for itemId: String) -> URL? {
        guard isConnected, let base, let key = LibraryShare.key,
              libraryIds.contains(itemId),
              var c = URLComponents(url: base.appendingPathComponent("v1/track/\(itemId)"), resolvingAgainstBaseURL: false)
        else { return nil }
        c.queryItems = [URLQueryItem(name: "key", value: key)]
        return c.url
    }

    /// Cover art on the Mac, for an artwork id.
    public func artworkURL(for artworkId: String) -> URL? {
        guard isConnected, let base, let key = LibraryShare.key,
              var c = URLComponents(url: base.appendingPathComponent("v1/art/\(artworkId)"), resolvingAgainstBaseURL: false)
        else { return nil }
        c.queryItems = [URLQueryItem(name: "key", value: key)]
        return c.url
    }

    // MARK: Copy to Mac

    /// Whether the Mac already has this track.
    public func macHas(_ itemId: String) -> Bool {
        libraryIds.contains(itemId)
    }

    /// Copies these downloaded tracks to the Mac, one at a time.
    public func copyToMac(_ items: [BaseItem]) {
        guard !copying, isConnected else { return }
        let todo = items.filter { !macHas($0.Id) && DownloadManager.shared.localFileURL(for: $0.Id) != nil }
        guard !todo.isEmpty else { return }
        copying = true
        copyDone = 0; copyFailed = 0
        copyTotal = todo.count
        copyTask = Task { @MainActor in
            var sentArt = Set<String>()
            for item in todo {
                if Task.isCancelled { break }
                copyCurrent = item.Name
                let art = item.artworkItemId
                if !sentArt.contains(art), let artURL = DownloadManager.shared.localArtworkURL(forArtworkId: art) {
                    sentArt.insert(art)
                    _ = await upload(path: "v1/art/\(art)", file: artURL, item: nil)
                }
                guard let file = DownloadManager.shared.localFileURL(for: item.Id) else { copyFailed += 1; continue }
                let ok = await upload(path: "v1/track/\(item.Id)", file: file, item: item)
                if ok { copyDone += 1 } else { copyFailed += 1 }
            }
            DebugLog.write("[Share] copied \(copyDone)/\(copyTotal) to Mac, \(copyFailed) failed")
            copyCurrent = nil
            copying = false
            await loadLibrary()
        }
    }

    public func cancelCopy() { copyTask?.cancel() }

    private func upload(path: String, file: URL, item: BaseItem?) async -> Bool {
        guard let base, let key = LibraryShare.key,
              var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { return false }
        if item != nil { c.queryItems = [URLQueryItem(name: "ext", value: file.pathExtension)] }
        guard let url = c.url else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.timeoutInterval = 300
        req.setValue(key, forHTTPHeaderField: LibraryShare.keyHeader)
        if let item, let json = try? JSONEncoder().encode(item) {
            req.setValue(json.base64EncodedString(), forHTTPHeaderField: LibraryShare.itemHeader)
        }
        do {
            let (_, resp) = try await session.upload(for: req, fromFile: file)
            return (resp as? HTTPURLResponse)?.statusCode == 201
        } catch {
            DebugLog.write("[Share] upload \(path) failed: \(error.localizedDescription)")
            return false
        }
    }
}
#endif
