import Foundation

public enum ProProductIDs {
    public static let lifetime = "com.giantmushroom.bolera.pro"
    /// Same unlock at a lower price, offered to Cinera Pro owners.
    public static let cineraOwner = "com.giantmushroom.bolera.pro.cinera"
    public static let all: [String] = [lifetime, cineraOwner]
}
