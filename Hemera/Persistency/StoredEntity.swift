import HAKit
import HemeraLog
import SwiftData
import Foundation

/// Protocol for entities that can be persisted and updated from Home Assistant.
///
/// Conforming types must provide:
/// - A static `domain` identifying the HA domain (e.g., "light", "cover")
/// - A settable `entityId` for storage lookup
/// - An `area` relationship for area assignment
/// - An `update(from:)` method to sync with HA state
/// - An `isAvailable` flag (app-computed, not HA state — see below)
/// - An `entityIdPredicate` for type-safe entity lookup
///
/// Default implementations of `performUpsert`, `assignAreaIfMatch`, and
/// `assignDeviceIdIfMatch` are provided via protocol extension — conforming
/// types do not need to implement these.
protocol StoredEntity: PersistentModel {
    static var domain: String { get }
    var entityId: String { get set }
    var name: String { get }
    var deviceId: String? { get set }
    var area: AreaEntity? { get set }

    /// Whether the Home Assistant server currently reports this entity.
    ///
    /// This is app-computed metadata, distinct from HA's native `"unavailable"` state
    /// (which means the device is temporarily unreachable). `isAvailable == false` means
    /// the entity was not present in the last full sync from the server, yet not known to be deleted
    /// either: it is disabled, say, or its integration isn't loaded.
    var isAvailable: Bool { get set }

    /**
     Whether the user has hidden this entity from the Areas tab.

     Local-only Hemera preference — unrelated to Home Assistant's own entity
     visibility. Hidden entities are dropped from the area-detail grid, but remain
     fully functional elsewhere (e.g. pinned Home tiles).
    */
    var isHidden: Bool { get set }

    /**
     Whether Home Assistant marks this entity hidden (`hidden_by` in the entity
     registry). A highest-priority, read-only filter: HA-hidden entities are
     dropped from the Areas tab entirely — not even shown in Show/Hide mode. Our
     local `isHidden` only ever applies to entities HA still considers visible.
    */
    var isHiddenInHA: Bool { get set }

    /// Home Assistant's permanent id for this entity, which a changed `entityId` keeps. `nil` when it has none.
    var registryId: String? { get set }

    /// Returns a predicate matching a single entity by its entityId.
    ///
    /// Each concrete `@Model` type must implement this so that `#Predicate` expands
    /// at the concrete type level. `#Predicate` must never reference `StoredEntity`
    /// properties through any generic or protocol-extension context — only from
    /// concrete `@Model` type scope — to avoid SwiftData keypath identity mismatches
    /// in release builds.
    static func entityIdPredicate(_ id: String) -> Predicate<Self>

    init(entityId: String)
    func update(from entity: HAEntity)
}

// MARK: - Default Persistence Implementations
// Note: These are extension methods (not protocol requirements), so they use static dispatch.
// Entity types cannot override them. If a custom upsert is ever needed, promote to protocol requirements.

extension StoredEntity {

    /// Upserts an entity from Home Assistant into storage.
    /// Fetches by entityId using a predicate for O(1) lookup, then updates or inserts.
    static func performUpsert(in context: ModelContext, from entity: HAEntity) {
        let id = entity.entityId
        let descriptor = FetchDescriptor<Self>(
            predicate: entityIdPredicate(id)
        )

        let existing: Self?
        do {
            existing = try context.fetch(descriptor).first
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entity \(id) for upsert", cause: error)
            existing = nil
        }

        if let existing {
            existing.update(from: entity)
            existing.isAvailable = true
        } else {
            let newEntity = Self(entityId: id)
            newEntity.update(from: entity)
            newEntity.isAvailable = true
            context.insert(newEntity)
        }
    }

    /// Fetches a single entity by its entityId, or nil if not found.
    static func fetch(byId entityId: String, in context: ModelContext) -> Self? {
        let descriptor = FetchDescriptor<Self>(
            predicate: entityIdPredicate(entityId)
        )
        do {
            return try context.fetch(descriptor).first
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entity \(entityId)", cause: error)
            return nil
        }
    }

    /// Assigns an area to the entity with the given ID, if this type owns it.
    static func assignAreaIfMatch(_ area: AreaEntity, entityId: String, in context: ModelContext) {
        let descriptor = FetchDescriptor<Self>(
            predicate: entityIdPredicate(entityId)
        )
        do {
            try context.fetch(descriptor).first?.area = area
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entity \(entityId) for area assignment", cause: error)
        }
    }

    /// Assigns a device ID to the entity with the given entity ID, if this type owns it.
    /// Also stores `entityName` on types that show it (`RegistryNamed`); `nil` clears a stale one.
    static func assignDeviceIdIfMatch(
        _ deviceId: String, entityName: String? = nil, entityId: String, in context: ModelContext
    ) {
        let descriptor = FetchDescriptor<Self>(
            predicate: entityIdPredicate(entityId)
        )
        do {
            let entity = try context.fetch(descriptor).first
            entity?.deviceId = deviceId
            (entity as? any RegistryNamed)?.entityName = entityName
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entity \(entityId) for device ID assignment", cause: error)
        }
    }

    /// Marks all entities of this type as unavailable if their entityId is not in the given set.
    /// Called after a full sync. Ones deleted from the server are then removed by `deleteMissing`.
    static func markMissingAsUnavailable(serverEntityIds: Set<String>, in context: ModelContext) {
        let descriptor = FetchDescriptor<Self>()
        let allEntities: [Self]
        do {
            allEntities = try context.fetch(descriptor)
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entities for availability check", cause: error)
            return
        }
        for entity in allEntities where !serverEntityIds.contains(entity.entityId) {
            entity.isAvailable = false
        }
    }

    /// Deletes all entities of this type whose entityId is not in the given set.
    static func deleteMissing(knownEntityIds: Set<String>, in context: ModelContext) {
        let allEntities: [Self]
        do {
            allEntities = try context.fetch(FetchDescriptor<Self>())
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entities for deletion", cause: error)
            return
        }
        for entity in allEntities where !knownEntityIds.contains(entity.entityId) {
            context.delete(entity)
        }
    }

    /// Finds entities of this type whose id Home Assistant changed, as `old id → new id`.
    static func renames(entityIdsByRegistryId: [String: String], in context: ModelContext) -> [String: String] {
        var renames: [String: String] = [:]
        for entity in (try? context.fetch(FetchDescriptor<Self>())) ?? [] {
            guard let newId = entity.registryId.flatMap({ entityIdsByRegistryId[$0] }), newId != entity.entityId
            else { continue }
            renames[entity.entityId] = newId
        }
        return renames
    }

    /// Moves an entity to its new id. If that id is already stored, its row takes over what the old one had.
    static func rename(from oldId: String, to newId: String, in context: ModelContext) {
        guard let entity = fetch(byId: oldId, in: context) else { return }
        if let successor = fetch(byId: newId, in: context) {
            successor.isHidden = entity.isHidden
            successor.area = successor.area ?? entity.area
            successor.deviceId = successor.deviceId ?? entity.deviceId
            context.delete(entity)
        } else {
            entity.entityId = newId
        }
    }

    /// Stores each entity's permanent registry id. Writes only on change to avoid spurious observation.
    static func assignRegistryIds(_ registryIdsByEntityId: [String: String], in context: ModelContext) {
        for entity in (try? context.fetch(FetchDescriptor<Self>())) ?? [] {
            let registryId = registryIdsByEntityId[entity.entityId]
            if entity.registryId != registryId {
                entity.registryId = registryId
            }
        }
    }

    /// Deletes the entity with the given ID, if this type owns it.
    static func deleteIfMatch(entityId: String, in context: ModelContext) {
        guard let entity = fetch(byId: entityId, in: context) else { return }
        context.delete(entity)
    }

    /**
     Sets `isHiddenInHA` from the set of entity IDs Home Assistant marks hidden
     (`hidden_by != nil`). Writes only on change to avoid spurious observation.
     Called during a full sync and only when the entity-registry fetch succeeded,
     so a transient failure never clears HA-hidden state.
    */
    static func applyHAHidden(hiddenEntityIds: Set<String>, in context: ModelContext) {
        let descriptor = FetchDescriptor<Self>()
        let allEntities: [Self]
        do {
            allEntities = try context.fetch(descriptor)
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entities for HA-hidden sync", cause: error)
            return
        }
        for entity in allEntities {
            let hidden = hiddenEntityIds.contains(entity.entityId)
            if entity.isHiddenInHA != hidden {
                entity.isHiddenInHA = hidden
            }
        }
    }

    /**
     Clears the area link on all entities of this type whose entityId is not in the given set.
     Called during a full sync — only when the area-mapping fetch succeeded — so an entity
     removed from all areas server-side moves back to Unassigned instead of sticking to its
     old area. Fetches all of `Self` and filters in Swift (no `#Predicate` in generic scope,
     matching `markMissingAsUnavailable`).
     */
    static func clearAreaIfNotIn(_ keptEntityIds: Set<String>, in context: ModelContext) {
        let descriptor = FetchDescriptor<Self>()
        let allEntities: [Self]
        do {
            allEntities = try context.fetch(descriptor)
        } catch {
            Log.warning("Failed to fetch \(Self.domain) entities for area reconciliation", cause: error)
            return
        }
        for entity in allEntities where entity.area != nil && !keptEntityIds.contains(entity.entityId) {
            entity.area = nil
        }
    }
}

/// An entity shown by its registry name (`name ?? original_name`), which every full sync refreshes.
protocol RegistryNamed: AnyObject {
    var entityName: String? { get set }
}
