import Foundation

/// Offline library sharing between the Mac and iPhone apps (Pro).
///
/// The Mac app serves its downloaded music over HTTP on the local network and
/// advertises it with Bonjour. The iPhone app finds it, browses and plays that
/// library without the Jellyfin server, and can copy its own downloads to the
/// Mac.
///
/// Pairing is automatic: the Mac puts a random key in the iCloud key-value
/// store, which only the user's own devices (same Apple ID, same app) can
/// read. Every request must carry it, so other people on the network can see
/// that a Mac is sharing but can't read or add anything.
public enum LibraryShare {
    /// Bonjour service type. Listed under `NSBonjourServices` in both apps.
    public static let serviceType = "_bolera-share._tcp"
    /// API version in every path, so a future change can be detected.
    static let apiPrefix = "/v1"
    /// Request header (or `key` query item, for player URLs) holding the key.
    static let keyHeader = "X-Bolera-Key"
    /// Header carrying the uploaded track's metadata (base64 JSON `BaseItem`).
    static let itemHeader = "X-Bolera-Item"

    static let kvsKey = "bolera.share.key"
    /// Mac only: whether to share. On by default for Pro users.
    public static let enabledKey = "bolera.share.enabled"

    /// The shared key, if iCloud has delivered one.
    public static var key: String? {
        let k = CloudKVS.data(forKey: kvsKey).flatMap { String(data: $0, encoding: .utf8) }
        return (k?.isEmpty == false) ? k : nil
    }

    /// Mac only: returns the key, creating one if none exists yet.
    public static func ensureKey() -> String {
        if let k = key { return k }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let k = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        CloudKVS.set(Data(k.utf8), forKey: kvsKey)
        CloudKVS.synchronize()
        return k
    }

    /// Mac only: replaces the key, cutting off every device until iCloud
    /// delivers the new one.
    public static func resetKey() {
        CloudKVS.removeObject(forKey: kvsKey)
        _ = ensureKey()
    }

    /// Compares without stopping at the first difference.
    static func keysMatch(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    /// What `GET /v1/library` returns.
    public struct Library: Codable, Sendable {
        public let name: String
        public let tracks: [BaseItem]
        public let albumIds: [String]
        public let playlists: [DownloadManager.DownloadedPlaylist]
    }
}
