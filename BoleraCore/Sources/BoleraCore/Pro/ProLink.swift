import Foundation
import Security
import StoreKit

/// Lets Giant Mushroom's apps (Bolera, Cinera) see each other's Pro purchase,
/// so owners of one get the other's Pro at a discount.
///
/// Each app writes a small marker to a keychain access group that only apps
/// signed by this team can use. Markers are synchronizable, so they travel
/// through iCloud Keychain: a purchase on the iPhone is seen on the iPad and
/// the Mac too. Both apps must use exactly the same group, service and
/// account names (see docs/pro-link.md in the Cinera repo).
public enum ProLink {
    /// Shared keychain group, listed in both apps' keychain-access-groups.
    public static let accessGroup = "J4UJD4Z33J.com.giantmushroom.shared"
    static let service = "com.giantmushroom.pro"

    public enum App: String, Sendable { case cinera, bolera }

    /// What an app records about its own Pro purchase.
    public struct Marker: Codable, Sendable {
        public var app: String
        public var productID: String
        public var originalTransactionID: String
        public var purchaseDate: Date
        /// The App Store's signed transaction, kept for later verification.
        public var jws: String
    }

    /// Records this app's Pro purchase for the other apps to see.
    public static func publish(_ app: App, transaction tx: Transaction, jws: String) {
        let marker = Marker(app: app.rawValue, productID: tx.productID,
                            originalTransactionID: String(tx.originalID),
                            purchaseDate: tx.originalPurchaseDate, jws: jws)
        guard let data = try? JSONEncoder().encode(marker) else { return }
        // Skip the write when nothing changed (it runs on every launch).
        if let existing = read(app), existing.originalTransactionID == marker.originalTransactionID { return }
        SecItemDelete(query(app, forWrite: true) as CFDictionary)
        var add = query(app, forWrite: true)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        DebugLog.write("[ProLink] published \(app.rawValue) status=\(status)")
    }

    /// Removes this app's marker (the purchase was refunded).
    public static func remove(_ app: App) {
        SecItemDelete(query(app, forWrite: false) as CFDictionary)
    }

    /// The other app's marker, if its Pro was bought on any of the user's devices.
    public static func read(_ app: App) -> Marker? {
        var q = query(app, forWrite: false)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Marker.self, from: d)
    }

    public static func owns(_ app: App) -> Bool { read(app) != nil }

    private static func query(_ app: App, forWrite: Bool) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: app.rawValue,
         kSecAttrAccessGroup as String: accessGroup,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrSynchronizable as String: forWrite ? (true as Any) : (kSecAttrSynchronizableAny as Any)]
    }
}
