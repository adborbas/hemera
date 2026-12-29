import SwiftData
import TileGridEngine

@Model
final class HomeTile {
    @Attribute(.unique)
    var entityId: String

    var sortOrder: Int
    var tileSizeRaw: String

    var tileSize: TileSize {
        get {
            switch tileSizeRaw {
            case "medium": .medium
            case "large": .large
            default: .small
            }
        }
        set {
            switch newValue {
            case .small: tileSizeRaw = "small"
            case .medium: tileSizeRaw = "medium"
            case .large: tileSizeRaw = "large"
            }
        }
    }

    init(entityId: String, tileSize: TileSize = .small, sortOrder: Int) {
        self.entityId = entityId
        self.sortOrder = sortOrder
        self.tileSizeRaw = "small"
        self.tileSize = tileSize
    }

    /**
     Deletes home tiles whose entity is deleted from the server. Called on sync against every
     entity id the server knows, with or without a state, so an unavailable or disabled entity
     keeps its tile. Skips pruning when the set is empty (a suspect/failed sync).
     */
    static func pruneOrphaned(keeping knownEntityIds: Set<String>, in context: ModelContext) {
        guard !knownEntityIds.isEmpty else { return }
        guard let tiles = try? context.fetch(FetchDescriptor<HomeTile>()) else { return }
        for tile in tiles where !knownEntityIds.contains(tile.entityId) {
            context.delete(tile)
        }
    }

    /// Moves an entity's tile to its new id, unless that id already has one.
    static func rename(from oldId: String, to newId: String, in context: ModelContext) {
        guard let tiles = try? context.fetch(FetchDescriptor<HomeTile>()),
              let tile = tiles.first(where: { $0.entityId == oldId })
        else { return }
        if tiles.contains(where: { $0.entityId == newId }) {
            context.delete(tile)
        } else {
            tile.entityId = newId
        }
    }

    static func delete(entityId: String, in context: ModelContext) {
        guard let tiles = try? context.fetch(FetchDescriptor<HomeTile>()) else { return }
        for tile in tiles where tile.entityId == entityId {
            context.delete(tile)
        }
    }
}
