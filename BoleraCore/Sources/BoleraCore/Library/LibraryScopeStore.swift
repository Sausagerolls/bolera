import Foundation
import Combine

/// Which music library the Library tab shows when the server has more than
/// one: all of them (the default) or a single one.
///
/// Artists and Albums are scoped server-side (`ParentId`). Lists that can't be
/// asked per library (favourites, genre and tag results) are filtered here
/// against the library's album and artist ids, resolved from the server the
/// same way `LibraryVisibilityStore` resolves hidden libraries.
@MainActor
public final class LibraryScopeStore: ObservableObject {
    public static let shared = LibraryScopeStore()

    /// Visible (not hidden) music libraries, in server order.
    @Published public private(set) var libraries: [BaseItem] = []
    /// The chosen library id; nil shows every library.
    @Published public private(set) var selectedId: String?

    private var albumIds: Set<String> = []
    private var artistIds: Set<String> = []
    private var resolvedFor: String?

    private static let key = "bolera.library.scope"
    private static let librariesKey = "bolera.library.scope.libraries"

    private init() {
        selectedId = UserDefaults.standard.string(forKey: Self.key)
        if let data = UserDefaults.standard.data(forKey: Self.librariesKey),
           let saved = try? JSONDecoder().decode([BaseItem].self, from: data) {
            libraries = saved
        }
    }

    /// Only offered when there's a choice to make.
    public var hasChoice: Bool { libraries.count > 1 }

    /// The library to show, or nil for all. Ignores a choice that's no longer
    /// a visible library, or when only one library is left.
    public var activeId: String? {
        guard hasChoice, let id = selectedId, libraries.contains(where: { $0.Id == id }) else { return nil }
        return id
    }

    public var activeName: String? {
        activeId.flatMap { id in libraries.first { $0.Id == id }?.Name }
    }

    public func select(_ id: String?) {
        selectedId = id
        UserDefaults.standard.set(id, forKey: Self.key)
    }

    /// Reloads the list of music libraries (on Library tab load).
    public func loadLibraries(client: JellyfinClient) async {
        guard let views = try? await client.userViews() else { return }
        let hidden = LibraryVisibilityStore.shared.hidden
        let music = views.filter { $0.CollectionType == "music" && !hidden.contains($0.Id) }
        if music.map(\.Id) != libraries.map(\.Id) || music.map(\.Name) != libraries.map(\.Name) {
            libraries = music
            if let data = try? JSONEncoder().encode(music) {
                UserDefaults.standard.set(data, forKey: Self.librariesKey)
            }
        }
    }

    /// Fetches the active library's album and artist ids if not done yet.
    /// Call before `filter`.
    public func prepare(client: JellyfinClient) async {
        guard let id = activeId, resolvedFor != id else { return }
        let ids = await client.contentIds(inLibrary: id)
        // The choice may have changed while waiting.
        guard activeId == id else { return }
        albumIds = ids.albums
        artistIds = ids.artists
        resolvedFor = id
    }

    /// Keeps only items from the active library. Tracks match by album.
    public func filter(_ items: [BaseItem]) -> [BaseItem] {
        guard let id = activeId, resolvedFor == id else { return items }
        return items.filter { item in
            if item.ParentId == id { return true }
            switch item.type {
            case "MusicAlbum": return albumIds.contains(item.Id)
            case "MusicArtist": return artistIds.contains(item.Id)
            default: return item.AlbumId.map { albumIds.contains($0) } ?? false
            }
        }
    }
}
