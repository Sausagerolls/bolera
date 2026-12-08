import Foundation
import StoreKit
import Combine

/// Single source of truth for whether the user owns Bolera Pro.
/// Loads products from StoreKit, observes transactions for the lifetime
/// of the app, and persists the last-known entitlement so UI doesn't
/// flicker offline. Designed as a `@MainActor` singleton.
@MainActor
public final class ProEntitlementStore: ObservableObject {

    public static let shared = ProEntitlementStore()

    /// True iff the user has unlocked Bolera Pro on this Apple ID.
    @Published public private(set) var isPro: Bool
    /// Loaded Product metadata so the paywall can show price + title.
    @Published public private(set) var products: [Product] = []
    /// In-progress purchase, used by paywall for spinner state.
    @Published public private(set) var purchaseInFlight: Bool = false
    /// Last error surfaced from a purchase or restore attempt.
    @Published public var lastError: String?
    /// The user owns Cinera Pro (on any of their devices), so Bolera Pro is
    /// offered at the lower price.
    @Published public private(set) var ownsCineraPro = ProLink.owns(.cinera)

    /// The regular-price unlock.
    public var fullPriceProduct: Product? { products.first { $0.id == ProProductIDs.lifetime } }
    /// What the paywall sells: the Cinera owner price when it applies.
    public var product: Product? {
        if ownsCineraPro, let p = products.first(where: { $0.id == ProProductIDs.cineraOwner }) { return p }
        return fullPriceProduct
    }
    /// The paywall is showing the discounted price.
    public var hasCineraDiscount: Bool {
        #if DEBUG
        if let m = Self.previewMode { return m == "cinera" }
        #endif
        return product?.id == ProProductIDs.cineraOwner
    }
    /// Price on the paywall's buy button.
    public var displayPrice: String? {
        #if DEBUG
        if let m = Self.previewMode { return m == "cinera" ? "£2.99" : "£4.99" }
        #endif
        return product?.displayPrice
    }
    /// The regular price (shown struck through with the discount).
    public var fullDisplayPrice: String? {
        #if DEBUG
        if Self.previewMode != nil { return "£4.99" }
        #endif
        return fullPriceProduct?.displayPrice
    }

    #if DEBUG
    /// `-paywallPreview regular|cinera`: opens straight to the paywall with
    /// App Store prices, for App Store Connect review screenshots
    /// (simulators have no store).
    public static let previewMode = UserDefaults.standard.string(forKey: "paywallPreview")
    #endif
    /// Cinera Pro is owned but the App Store didn't return the discounted
    /// product (not created yet, or not ready in App Store Connect).
    public var discountProductMissing: Bool {
        ownsCineraPro && !products.isEmpty && !products.contains { $0.id == ProProductIDs.cineraOwner }
    }

    private static let cacheKey = "bolera.pro.isPro"
    private static let debugOverrideKey = "bolera.pro.debugSimulate"
    private var updatesTask: Task<Void, Never>?

    #if DEBUG
    /// Debug-only "Simulate Pro" switch (Settings → bottom). OFF by default so
    /// the real auto-hide behaviour is preserved; flip it on to test Pro
    /// features on a cabled Debug build, which otherwise can't see the
    /// App Store / TestFlight entitlement and reports not-Pro.
    @Published public var debugSimulatePro: Bool = UserDefaults.standard.bool(forKey: ProEntitlementStore.debugOverrideKey) {
        didSet {
            UserDefaults.standard.set(debugSimulatePro, forKey: Self.debugOverrideKey)
            recomputeWithOverride()
        }
    }
    private var realIsPro = false
    private func recomputeWithOverride() { isPro = realIsPro || debugSimulatePro }

    /// Debug-only: show the Cinera Pro owner price.
    @Published public var debugSimulateCineraOwner: Bool = UserDefaults.standard.bool(forKey: "bolera.pro.debugSimulateCinera") {
        didSet {
            UserDefaults.standard.set(debugSimulateCineraOwner, forKey: "bolera.pro.debugSimulateCinera")
            recheckDiscount()
        }
    }
    #endif

    /// Looks again for Cinera Pro (cheap; call when the paywall opens).
    public func recheckDiscount() {
        var owns = ProLink.owns(.cinera)
        #if DEBUG
        if debugSimulateCineraOwner { owns = true }
        #endif
        if ownsCineraPro != owns { ownsCineraPro = owns }
    }

    private init() {
        self.isPro = UserDefaults.standard.bool(forKey: Self.cacheKey)
        #if DEBUG
        self.realIsPro = self.isPro
        recomputeWithOverride()
        #endif
        self.updatesTask = Task { [weak self] in
            await self?.listenForTransactionUpdates()
        }
        Task { await refresh() }
    }

    deinit {
        updatesTask?.cancel()
    }

    /// Loads product metadata and recomputes the current entitlement.
    public func refresh() async {
        recheckDiscount()
        await loadProducts()
        await recomputeEntitlement()
    }

    private func loadProducts() async {
        do {
            let loaded = try await Product.products(for: ProProductIDs.all)
            self.products = loaded.sorted { $0.price < $1.price }
            DebugLog.write("[Pro] loaded products: \(loaded.map { "\($0.id) \($0.displayPrice)" }.joined(separator: ", ")); Cinera Pro owner: \(ownsCineraPro)")
        } catch {
            self.lastError = error.localizedDescription
        }
    }

    /// Walks current entitlements and updates `isPro`.
    public func recomputeEntitlement() async {
        var owned = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let tx) = result,
               ProProductIDs.all.contains(tx.productID),
               tx.revocationDate == nil {
                owned = true
                // Let Cinera see Bolera Pro (for its own discount).
                ProLink.publish(.bolera, transaction: tx, jws: result.jwsRepresentation)
            }
        }
        setPro(owned)
    }

    /// Buy the Pro unlock (at the Cinera owner price when it applies).
    public func purchaseLifetime() async {
        recheckDiscount()
        guard let product else {
            lastError = "Pro product not loaded yet. Try again in a moment."
            await loadProducts()
            return
        }
        await purchase(product)
    }

    private func purchase(_ product: Product) async {
        purchaseInFlight = true
        defer { purchaseInFlight = false }
        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                if case .verified(let tx) = verification {
                    await tx.finish()
                    ProLink.publish(.bolera, transaction: tx, jws: verification.jwsRepresentation)
                    setPro(true)
                }
            case .userCancelled:
                break
            case .pending:
                // Ask-to-buy etc. — entitlement will arrive via Transaction.updates.
                break
            @unknown default:
                break
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Apple-required restore-purchases path.
    public func restore() async {
        purchaseInFlight = true
        defer { purchaseInFlight = false }
        do {
            try await AppStore.sync()
            await recomputeEntitlement()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func listenForTransactionUpdates() async {
        for await result in Transaction.updates {
            if case .verified(let tx) = result {
                await tx.finish()
                if tx.revocationDate != nil, ProProductIDs.all.contains(tx.productID) { ProLink.remove(.bolera) }
                await recomputeEntitlement()
            }
        }
    }

    private func setPro(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: Self.cacheKey)
        #if DEBUG
        realIsPro = value
        recomputeWithOverride()
        #else
        if isPro != value { isPro = value }
        #endif
    }
}
