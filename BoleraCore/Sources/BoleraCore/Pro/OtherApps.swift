import SwiftUI

/// Giant Mushroom's other apps, linked from Settings.
public enum OtherApps {
    /// Cinera's App Store id (the number in its App Store link). Until it's
    /// set, the link searches the App Store for Cinera.
    public static let cineraAppStoreID: String? = "6840117820"

    public static var cineraURL: URL {
        if let id = cineraAppStoreID { return URL(string: "https://apps.apple.com/app/id\(id)")! }
        #if os(macOS)
        return URL(string: "macappstore://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?q=Cinera%20Jellyfin")!
        #else
        return URL(string: "itms-apps://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?media=software&term=Cinera%20Jellyfin")!
        #endif
    }
}

/// Settings row promoting Cinera, the video app for Jellyfin.
public struct CineraPromoRow: View {
    @Environment(\.openURL) private var openURL
    public init() {}
    public var body: some View {
        Button { openURL(OtherApps.cineraURL) } label: {
            HStack(spacing: 14) {
                Image("CineraIcon")
                    .resizable()
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cinera").font(.headline)
                    Text("Your Jellyfin films and shows, beautifully played. From the makers of Bolera.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.right.square").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cinera, video app for Jellyfin. Opens the App Store.")
    }
}

/// Paywall note when the Cinera Pro owner price applies.
public struct CineraDiscountNote: View {
    let fullPrice: String?
    public init(fullPrice: String?) { self.fullPrice = fullPrice }
    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "gift.fill").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Thanks for owning Cinera Pro").font(.subheadline.weight(.semibold))
                if let fullPrice {
                    (Text("Your price for Bolera Pro is discounted. Usually ") + Text(fullPrice).strikethrough() + Text("."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Your price for Bolera Pro is discounted.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
