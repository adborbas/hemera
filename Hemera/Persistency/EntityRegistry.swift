import SwiftData
import Synchronization
import HAKit
import HemeraLog
import Foundation

/// Central registry for entity types, enabling scalable entity type support.
///
/// Entity types are registered once at app startup in `AppEnvironment.registerEntities()`.
/// The registry dispatches upserts and area assignments to the correct entity type by domain.
///
/// Thread-safe: `registrations` is protected by a `Mutex`. Registration happens once at
/// startup, then only read operations occur during sync.
final class EntityRegistry: Sendable {

    struct Registration: Sendable {
        let domain: String
        let entityType: any StoredEntity.Type
        let upsert: @Sendable (ModelContext, HAEntity) -> Void
        let assignArea: @Sendable (AreaEntity, String, ModelContext) -> Void
        let assignDeviceId: @Sendable (String, String?, String, ModelContext) -> Void
        let markMissing: @Sendable (Set<String>, ModelContext) -> Void
        let deleteMissing: @Sendable (Set<String>, ModelContext) -> Void
        let delete: @Sendable (String, ModelContext) -> Void
        let renames: @Sendable ([String: String], ModelContext) -> [String: String]
        let rename: @Sendable (String, String, ModelContext) -> Void
        let assignRegistryIds: @Sendable ([String: String], ModelContext) -> Void
        let clearAreas: @Sendable (Set<String>, ModelContext) -> Void
        let applyHAHidden: @Sendable (Set<String>, ModelContext) -> Void
    }

    static let shared = EntityRegistry()

    private let registrations = Mutex<[String: Registration]>([:])

    private init() {
        // Empty - registrations are triggered externally to avoid circular dependency
    }

    /// Registers an entity type with its persistence closures.
    /// Called once from `AppEnvironment.registerEntities()` at app startup.
    func register<T: StoredEntity>(_ type: T.Type) {
        let domain = type.domain
        registrations.withLock { dict in
            dict[domain] = Registration(
                domain: domain,
                entityType: type,
                upsert: { context, entity in
                    type.performUpsert(in: context, from: entity)
                },
                assignArea: { area, entityId, context in
                    type.assignAreaIfMatch(area, entityId: entityId, in: context)
                },
                assignDeviceId: { deviceId, entityName, entityId, context in
                    type.assignDeviceIdIfMatch(deviceId, entityName: entityName, entityId: entityId, in: context)
                },
                markMissing: { serverEntityIds, context in
                    type.markMissingAsUnavailable(serverEntityIds: serverEntityIds, in: context)
                },
                deleteMissing: { knownEntityIds, context in
                    type.deleteMissing(knownEntityIds: knownEntityIds, in: context)
                },
                delete: { entityId, context in
                    type.deleteIfMatch(entityId: entityId, in: context)
                },
                renames: { entityIdsByRegistryId, context in
                    type.renames(entityIdsByRegistryId: entityIdsByRegistryId, in: context)
                },
                rename: { oldId, newId, context in
                    type.rename(from: oldId, to: newId, in: context)
                },
                assignRegistryIds: { registryIdsByEntityId, context in
                    type.assignRegistryIds(registryIdsByEntityId, in: context)
                },
                clearAreas: { keptEntityIds, context in
                    type.clearAreaIfNotIn(keptEntityIds, in: context)
                },
                applyHAHidden: { hiddenEntityIds, context in
                    type.applyHAHidden(hiddenEntityIds: hiddenEntityIds, in: context)
                }
            )
        }
    }

    // MARK: - Delegation Methods

    /// Upserts an entity from Home Assistant into storage.
    /// Delegates to the registered entity type's implementation.
    func upsert(from entity: HAEntity, in context: ModelContext) {
        guard let registration = registrations.withLock({ $0[entity.domain] }) else { return }
        registration.upsert(context, entity)
    }

    /// Assigns an area to an entity by ID.
    func assignArea(_ area: AreaEntity, toEntityWithId entityId: String, in context: ModelContext) {
        guard let registration = registration(forEntityId: entityId) else { return }
        registration.assignArea(area, entityId, context)
    }

    /// Assigns a device ID to an entity by its entity ID.
    func assignDeviceId(
        _ deviceId: String, entityName: String? = nil, toEntityWithId entityId: String, in context: ModelContext
    ) {
        guard let registration = registration(forEntityId: entityId) else { return }
        registration.assignDeviceId(deviceId, entityName, entityId, context)
    }

    /// HA ids are `"<domain>.<object>"`, so one lookup replaces a fetch per registered type.
    private func registration(forEntityId entityId: String) -> Registration? {
        let domain = String(entityId.prefix { $0 != "." })
        return registrations.withLock { $0[domain] }
    }

    /// Marks entities as unavailable if they were not present in the last full sync.
    /// Dispatches to each registered entity type.
    func markMissingEntitiesAsUnavailable(serverEntityIds: Set<String>, in context: ModelContext) {
        let regs = registrations.withLock { Array($0.values) }
        for registration in regs {
            registration.markMissing(serverEntityIds, context)
        }
    }

    /// Deletes entities whose id is not in the given set. Dispatches to each registered entity type.
    func deleteMissingEntities(knownEntityIds: Set<String>, in context: ModelContext) {
        let regs = registrations.withLock { Array($0.values) }
        for registration in regs {
            registration.deleteMissing(knownEntityIds, context)
        }
    }

    /// Deletes a single entity by ID.
    func delete(entityId: String, in context: ModelContext) {
        registration(forEntityId: entityId)?.delete(entityId, context)
    }

    /// Finds entities of every type whose id Home Assistant changed, as `old id → new id`.
    func renames(entityIdsByRegistryId: [String: String], in context: ModelContext) -> [String: String] {
        let regs = registrations.withLock { Array($0.values) }
        return regs.reduce(into: [:]) { result, registration in
            result.merge(registration.renames(entityIdsByRegistryId, context)) { first, _ in first }
        }
    }

    /// Moves an entity to its new id. Home Assistant never changes the domain.
    func rename(from oldId: String, to newId: String, in context: ModelContext) {
        registration(forEntityId: oldId)?.rename(oldId, newId, context)
    }

    /// Stores Home Assistant's permanent registry ids. Dispatches to each registered entity type.
    func assignRegistryIds(_ registryIdsByEntityId: [String: String], in context: ModelContext) {
        let regs = registrations.withLock { Array($0.values) }
        for registration in regs {
            registration.assignRegistryIds(registryIdsByEntityId, context)
        }
    }

    /**
     Clears the area link on entities whose id is not in the given set.
     Dispatches to each registered entity type. Called during a full sync so
     entities the server no longer places in any area move back to Unassigned.
     */
    func clearAreasForEntities(notIn keptEntityIds: Set<String>, in context: ModelContext) {
        let regs = registrations.withLock { Array($0.values) }
        for registration in regs {
            registration.clearAreas(keptEntityIds, context)
        }
    }

    /**
     Sets `isHiddenInHA` on all entities from Home Assistant's registry hidden set
     (`hidden_by != nil`). Dispatches to each registered entity type. Called during
     a full sync, only when the entity-registry fetch succeeded.
    */
    func applyHAHidden(_ hiddenEntityIds: Set<String>, in context: ModelContext) {
        let regs = registrations.withLock { Array($0.values) }
        for registration in regs {
            registration.applyHAHidden(hiddenEntityIds, context)
        }
    }

    /// All registered entity types, for building the SwiftData Schema.
    var allEntityTypes: [any PersistentModel.Type] {
        registrations.withLock { $0.values.map { $0.entityType as any PersistentModel.Type } }
    }
}
