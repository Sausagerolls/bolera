#if os(macOS)
import Foundation
import Network
import Combine

/// Mac side of library sharing: a small HTTP/1.1 server on the local network.
///
/// Routes (all need the shared key, see `LibraryShare`):
/// - `GET  /v1/library`            the downloaded library as JSON
/// - `GET  /v1/track/{id}`         a track's file, with byte ranges for seeking
/// - `GET  /v1/art/{artworkId}`    cover art
/// - `PUT  /v1/track/{id}?ext=mp3` add a track (metadata in `X-Bolera-Item`)
/// - `PUT  /v1/art/{artworkId}`    add cover art
@MainActor
public final class ShareServer: ObservableObject {
    public static let shared = ShareServer()

    @Published public private(set) var isRunning = false
    /// Devices that made a request in the last minute.
    @Published public private(set) var recentClients: Int = 0
    /// Tracks received from other devices since launch.
    @Published public private(set) var receivedCount = 0
    @Published public private(set) var lastError: String?

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: ShareHTTPConnection] = [:]
    private var clientSeen: [String: Date] = [:]
    private let queue = DispatchQueue(label: "com.bolera.share.server")
    /// Whether sharing should be on; a failed start retries while true.
    private var wanted = false

    private var watchers: Set<AnyCancellable> = []

    private init() {}

    /// Runs the server whenever the user is Pro and sharing is on. Call once
    /// at launch; independent of any window being open.
    public func startAutomatically() {
        guard watchers.isEmpty else { return }
        UserDefaults.standard.register(defaults: [LibraryShare.enabledKey: true])
        let enabled = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .map { _ in UserDefaults.standard.bool(forKey: LibraryShare.enabledKey) }
            .prepend(UserDefaults.standard.bool(forKey: LibraryShare.enabledKey))
            .removeDuplicates()
        ProEntitlementStore.shared.$isPro.removeDuplicates()
            .combineLatest(enabled)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pro, on in
                MainActor.assumeIsolated { self?.update(enabled: pro && on) }
            }
            .store(in: &watchers)
    }

    /// Starts or stops to match `want`.
    public func update(enabled want: Bool) {
        wanted = want
        if want, listener == nil { start() } else if !want, listener != nil { stop() }
    }

    private func start() {
        DebugLog.write("[Share] starting server")
        let key = LibraryShare.ensureKey()
        do {
            let params = NWParameters.tcp
            params.includePeerToPeer = false
            let l = try NWListener(using: params)
            l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: LibraryShare.serviceType)
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        self?.lastError = nil
                        DebugLog.write("[Share] server ready on port \(l.port?.rawValue ?? 0)")
                    case .failed(let e):
                        guard let self else { return }
                        self.isRunning = false
                        // -65555 NoAuth: macOS hasn't been given local network
                        // permission yet (its prompt is showing). Keep retrying
                        // so sharing starts as soon as the user allows it.
                        self.lastError = "\(e)".contains("65555")
                            ? "Allow Bolera to use the local network in System Settings › Privacy & Security › Local Network."
                            : e.localizedDescription
                        DebugLog.write("[Share] server failed: \(e)")
                        self.stop()
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(5))
                            if self.wanted, self.listener == nil { self.start() }
                        }
                    case .waiting(let e):
                        DebugLog.write("[Share] server waiting: \(e)")
                    case .cancelled:
                        self?.isRunning = false
                    default: break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] nw in
                Task { @MainActor in self?.accept(nw, key: key) }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            lastError = error.localizedDescription
            DebugLog.write("[Share] could not start: \(error)")
        }
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        isRunning = false
    }

    private func accept(_ nw: NWConnection, key: String) {
        let conn = ShareHTTPConnection(nw, queue: queue, key: key, handler: { [weak self] req in
            await self?.handle(req) ?? .status(500)
        }, onClose: { [weak self] c in
            Task { @MainActor in self?.connections.removeValue(forKey: ObjectIdentifier(c)) }
        })
        connections[ObjectIdentifier(conn)] = conn
        conn.start()
    }

    private func noteClient(_ host: String) {
        let now = Date()
        clientSeen[host] = now
        clientSeen = clientSeen.filter { now.timeIntervalSince($0.value) < 60 }
        if recentClients != clientSeen.count { recentClients = clientSeen.count }
    }

    // MARK: Routes

    fileprivate func handle(_ req: ShareRequest) async -> ShareResponse {
        noteClient(req.peer)
        let parts = req.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, "/" + parts[0] == LibraryShare.apiPrefix else { return .status(404) }
        let dm = DownloadManager.shared
        switch (req.method, parts[1], parts.count) {
        case ("GET", "library", 2):
            let snap = dm.sharedLibrarySnapshot()
            let lib = LibraryShare.Library(name: Host.current().localizedName ?? "Mac",
                                           tracks: snap.tracks, albumIds: snap.albums, playlists: snap.playlists)
            guard let data = try? JSONEncoder().encode(lib) else { return .status(500) }
            return .data(data, type: "application/json")
        case ("GET", "track", 3):
            guard let url = dm.localFileURL(for: parts[2]) else { return .status(404) }
            return .file(url, type: Self.mimeType(url.pathExtension))
        case ("GET", "art", 3):
            guard let url = dm.localArtworkURL(forArtworkId: parts[2]) else { return .status(404) }
            return .file(url, type: "image/jpeg")
        case ("PUT", "track", 3):
            guard let body = req.bodyFile,
                  let b64 = req.headers[LibraryShare.itemHeader.lowercased()],
                  let json = Data(base64Encoded: b64),
                  let item = try? JSONDecoder().decode(BaseItem.self, from: json),
                  item.Id == parts[2] else { return .status(400) }
            let ext = (req.query["ext"] ?? "").filter { $0.isLetter || $0.isNumber }
            guard dm.importDownload(item, file: body, ext: String(ext.prefix(5))) else { return .status(500) }
            receivedCount += 1
            DebugLog.write("[Share] received '\(item.Name)'")
            return .status(201)
        case ("PUT", "art", 3):
            guard let body = req.bodyFile, let data = try? Data(contentsOf: body) else { return .status(400) }
            dm.importArtwork(data, artworkId: parts[2])
            try? FileManager.default.removeItem(at: body)
            return .status(201)
        default:
            return .status(404)
        }
    }

    static func mimeType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "mp3": return "audio/mpeg"
        case "m4a", "mp4", "aac": return "audio/mp4"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "aiff": return "audio/aiff"
        case "ogg", "opus": return "audio/ogg"
        default: return "application/octet-stream"
        }
    }
}

struct ShareRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]   // lowercased names
    let bodyFile: URL?
    let peer: String
}

enum ShareResponse: Sendable {
    case status(Int)
    case data(Data, type: String)
    case file(URL, type: String)
}

/// One keep-alive HTTP/1.1 connection. Requests are handled one at a time.
final class ShareHTTPConnection: @unchecked Sendable {
    private let nw: NWConnection
    private let queue: DispatchQueue
    private let key: String
    private let handler: @Sendable (ShareRequest) async -> ShareResponse
    private let onClose: @Sendable (ShareHTTPConnection) -> Void
    private var buffer = Data()
    private var closed = false

    /// Largest accepted header block and upload.
    private static let maxHeader = 64 * 1024
    private static let maxBody: Int64 = 2 * 1024 * 1024 * 1024
    private static let chunk = 256 * 1024

    init(_ nw: NWConnection, queue: DispatchQueue, key: String,
         handler: @escaping @Sendable (ShareRequest) async -> ShareResponse,
         onClose: @escaping @Sendable (ShareHTTPConnection) -> Void) {
        self.nw = nw; self.queue = queue; self.key = key
        self.handler = handler; self.onClose = onClose
    }

    func start() {
        nw.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        nw.start(queue: queue)
        readHeader()
    }

    func cancel() { nw.cancel() }

    private func close() {
        guard !closed else { return }
        closed = true
        nw.cancel()
        onClose(self)
    }

    private var peer: String {
        if case .hostPort(let host, _) = nw.endpoint { return "\(host)" }
        return "?"
    }

    // MARK: Reading

    private func readHeader() {
        if let r = buffer.range(of: Data("\r\n\r\n".utf8)) {
            let head = buffer.subdata(in: buffer.startIndex..<r.lowerBound)
            buffer.removeSubrange(buffer.startIndex..<r.upperBound)
            parse(head)
            return
        }
        guard buffer.count < Self.maxHeader else { return respond(.status(431), keepAlive: false) }
        nw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            if error != nil || (done && (data?.isEmpty ?? true)) { return self.close() }
            self.readHeader()
        }
    }

    private func parse(_ head: Data) {
        guard let text = String(data: head, encoding: .utf8) else { return respond(.status(400), keepAlive: false) }
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return respond(.status(400), keepAlive: false) }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let c = line.firstIndex(of: ":") else { continue }
            headers[line[..<c].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let method = String(first[0])
        let comps = URLComponents(string: String(first[1]))
        var query: [String: String] = [:]
        for q in comps?.queryItems ?? [] { query[q.name] = q.value ?? "" }
        let path = comps?.percentEncodedPath.removingPercentEncoding ?? "/"
        let keepAlive = headers["connection"]?.lowercased() != "close"

        let given = headers[LibraryShare.keyHeader.lowercased()] ?? query["key"] ?? ""
        guard LibraryShare.keysMatch(given, key) else {
            DebugLog.write("[Share] refused \(method) \(path) from \(peer): bad key")
            return respond(.status(401), keepAlive: false)
        }

        let length = Int64(headers["content-length"] ?? "0") ?? 0
        guard length >= 0, length <= Self.maxBody else { return respond(.status(413), keepAlive: false) }
        let range = headers["range"]
        let base = (method, path, query, headers)
        if length > 0 {
            readBody(length: length) { [weak self] file in
                guard let self else { return }
                guard let file else { return self.close() }
                self.dispatch(ShareRequest(method: base.0, path: base.1, query: base.2, headers: base.3,
                                           bodyFile: file, peer: self.peer), range: range, keepAlive: keepAlive)
            }
        } else {
            dispatch(ShareRequest(method: method, path: path, query: query, headers: headers,
                                  bodyFile: nil, peer: peer), range: range, keepAlive: keepAlive)
        }
    }

    /// Streams the request body to a temporary file.
    private func readBody(length: Int64, done: @escaping (URL?) -> Void) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else { return done(nil) }
        var remaining = length
        // Bytes already read past the header belong to the body.
        if !buffer.isEmpty {
            let take = buffer.prefix(Int(min(Int64(buffer.count), remaining)))
            fh.write(take)
            remaining -= Int64(take.count)
            buffer.removeFirst(take.count)
        }
        func next() {
            if remaining == 0 { try? fh.close(); return done(url) }
            nw.receive(minimumIncompleteLength: 1, maximumLength: Self.chunk) { data, _, finished, error in
                if let data, !data.isEmpty {
                    let take = data.prefix(Int(min(Int64(data.count), remaining)))
                    fh.write(take)
                    remaining -= Int64(take.count)
                    if take.count < data.count { self.buffer.append(data.suffix(from: data.startIndex + take.count)) }
                }
                if error != nil || (finished && remaining > 0) {
                    try? fh.close(); try? FileManager.default.removeItem(at: url)
                    return done(nil)
                }
                next()
            }
        }
        next()
    }

    private func dispatch(_ req: ShareRequest, range: String?, keepAlive: Bool) {
        Task {
            let res = await handler(req)
            if let f = req.bodyFile { try? FileManager.default.removeItem(at: f) }
            queue.async { self.respond(res, range: range, keepAlive: keepAlive) }
        }
    }

    // MARK: Writing

    private func respond(_ res: ShareResponse, range: String? = nil, keepAlive: Bool) {
        switch res {
        case .status(let code):
            sendHead(code, ["Content-Length": "0"], keepAlive: keepAlive) { self.finish(keepAlive) }
        case .data(let data, let type):
            sendHead(200, ["Content-Type": type, "Content-Length": "\(data.count)"], keepAlive: keepAlive) {
                self.nw.send(content: data, completion: .contentProcessed { _ in self.finish(keepAlive) })
            }
        case .file(let url, let type):
            sendFile(url, type: type, range: range, keepAlive: keepAlive)
        }
    }

    private func sendFile(_ url: URL, type: String, range: String?, keepAlive: Bool) {
        guard let fh = try? FileHandle(forReadingFrom: url),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
        else { return respond(.status(404), keepAlive: keepAlive) }
        var start: Int64 = 0, end: Int64 = size - 1, code = 200
        var headers = ["Content-Type": type, "Accept-Ranges": "bytes"]
        if let range, range.hasPrefix("bytes="), size > 0 {
            let spec = range.dropFirst(6).split(separator: ",")[0].split(separator: "-", omittingEmptySubsequences: false)
            if spec.count == 2 {
                if spec[0].isEmpty, let n = Int64(spec[1]) {            // last n bytes
                    start = max(0, size - n)
                } else if let a = Int64(spec[0]) {
                    start = a
                    if let b = Int64(spec[1]) { end = min(b, size - 1) }
                }
            }
            guard start <= end, start < size else {
                try? fh.close()
                return sendHead(416, ["Content-Range": "bytes */\(size)", "Content-Length": "0"], keepAlive: keepAlive) { self.finish(keepAlive) }
            }
            code = 206
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }
        let total = size == 0 ? 0 : end - start + 1
        headers["Content-Length"] = "\(total)"
        try? fh.seek(toOffset: UInt64(start))
        var remaining = total
        sendHead(code, headers, keepAlive: keepAlive) {
            func next() {
                guard remaining > 0, !self.closed else { try? fh.close(); return self.finish(keepAlive) }
                let data = fh.readData(ofLength: Int(min(Int64(Self.chunk), remaining)))
                guard !data.isEmpty else { try? fh.close(); return self.close() }
                remaining -= Int64(data.count)
                self.nw.send(content: data, completion: .contentProcessed { error in
                    if error != nil { try? fh.close(); return self.close() }
                    next()
                })
            }
            next()
        }
    }

    private func sendHead(_ code: Int, _ headers: [String: String], keepAlive: Bool, then: @escaping () -> Void) {
        var head = "HTTP/1.1 \(code) \(HTTPURLResponse.localizedString(forStatusCode: code).capitalized)\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        nw.send(content: Data(head.utf8), completion: .contentProcessed { error in
            if error != nil { return self.close() }
            then()
        })
    }

    private func finish(_ keepAlive: Bool) {
        if keepAlive, !closed { readHeader() } else { close() }
    }
}
#endif
