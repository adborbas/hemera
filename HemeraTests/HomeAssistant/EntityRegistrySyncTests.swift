import Foundation
import HAKit
import SwiftData
import Testing
@testable import Hemera

/// A deleted entity disappears, a renamed one moves, and one only missing from the states stays, unavailable.
@MainActor
struct EntityRegistrySyncTests {

    private let container: ModelContainer
    private let context: ModelContext
    private let service: HADataSyncService
    private let renamed: RenamedIds

    init() {
        let schema = Schema([LightEntity.self, AreaEntity.self, FloorEntity.self, HomeTile.self])
        container = try! ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext

        EntityRegistry.shared.register(LightEntity.self)

        let url = URL(string: "http://localhost:8123")!
        let renamed = RenamedIds()
        self.renamed = renamed
        service = HADataSyncService(
            connectionManager: HAConnectionManager(urlProvider: { url }, tokenProvider: { "" }),
            mainContext: context,
            entityRegistry: EntityRegistry.shared,
            iconResolver: IconTranslationsFixture.resolver(),
            onEntityRenamed: { renamed.ids.append($0) },
            onSyncComplete: { _ in }
        )

        context.insert(LightEntity(entityId: "light.gone", name: "Gone", state: .on))
        context.insert(HomeTile(entityId: "light.gone", sortOrder: 0))
        try! context.save()
    }

    // MARK: - Full sync

    @Test func applySyncPayload_missingFromStatesAndRegistry_deletesEntity() async throws {
        await service.applySyncPayload(try payload(registered: ["light.lamp"]))

        #expect(try storedIds() == ["light.lamp"])
        #expect(try homeTileIds().isEmpty)
    }

    /// Disabled in Home Assistant, or its integration is: no state, but still registered.
    @Test func applySyncPayload_missingFromStatesButRegistered_keepsEntityUnavailable() async throws {
        await service.applySyncPayload(try payload(registered: ["light.lamp", "light.gone"]))

        #expect(LightEntity.fetch(byId: "light.gone", in: context)?.isAvailable == false)
    }

    /// Entities set up in YAML without a `unique_id` are never in the registry.
    @Test func applySyncPayload_unregisteredButHasState_keepsEntity() async throws {
        await service.applySyncPayload(try payload(states: ["light.gone"], registered: []))

        #expect(LightEntity.fetch(byId: "light.gone", in: context)?.isAvailable == true)
    }

    @Test func applySyncPayload_registryFetchFailed_keepsEntity() async throws {
        await service.applySyncPayload(try payload(registered: nil))

        #expect(LightEntity.fetch(byId: "light.gone", in: context)?.isAvailable == false)
    }

    /// Home Assistant accepts connections while starting, before every entity has a state.
    @Test func applySyncPayload_serverNotFullyLoaded_keepsEntity() async throws {
        await service.applySyncPayload(try payload(registered: ["light.lamp"], isServerFullyLoaded: false))

        #expect(LightEntity.fetch(byId: "light.gone", in: context)?.isAvailable == false)
        #expect(try homeTileIds() == ["light.gone"])
    }

    // MARK: - Live

    @Test func handleRegistryUpdated_remove_deletesEntityAndHomeTile() throws {
        service.flushBufferedEvents()

        service.handleRegistryUpdated(registryEvent(action: "remove"))

        #expect(try storedIds().isEmpty)
        #expect(try homeTileIds().isEmpty)
        #expect(!context.hasChanges)
    }

    @Test func handleRegistryUpdated_update_keepsEntity() throws {
        service.flushBufferedEvents()

        service.handleRegistryUpdated(registryEvent(action: "update"))

        #expect(try storedIds() == ["light.gone"])
    }

    /// The snapshot may predate the deletion, so it must not bring the entity back.
    @Test func handleRegistryUpdated_duringSync_deletesOnceTheSnapshotLands() async throws {
        service.handleRegistryUpdated(registryEvent(action: "remove"))
        await service.applySyncPayload(try payload(states: ["light.gone"], registered: ["light.gone"]))
        service.flushBufferedEvents()

        #expect(try storedIds().isEmpty)
    }

    // MARK: - Renames

    /// Renamed while the app was closed: only the permanent registry id connects the two.
    @Test func applySyncPayload_entityIdChanged_keepsTileAndHiddenFlag() async throws {
        await service.applySyncPayload(try payload(states: ["light.gone"], registry: ["id1": "light.gone"]))
        LightEntity.fetch(byId: "light.gone", in: context)?.isHidden = true

        await service.applySyncPayload(try payload(states: ["light.new"], registry: ["id1": "light.new"]))

        #expect(try storedIds() == ["light.new"])
        #expect(LightEntity.fetch(byId: "light.new", in: context)?.isHidden == true)
        #expect(try homeTileIds() == ["light.new"])
    }

    /// Replacing a device: the old one is renamed out of the way and the new one takes its id.
    @Test func applySyncPayload_newDeviceTakesOverId_eachKeepsItsOwnTile() async throws {
        context.insert(HomeTile(entityId: "light.spare", sortOrder: 1))
        await service.applySyncPayload(try payload(
            states: ["light.gone", "light.spare"], registry: ["id1": "light.gone", "id2": "light.spare"]
        ))
        LightEntity.fetch(byId: "light.spare", in: context)?.isHidden = true

        await service.applySyncPayload(try payload(
            states: ["light.old", "light.gone"], registry: ["id1": "light.old", "id2": "light.gone"]
        ))

        #expect(LightEntity.fetch(byId: "light.old", in: context)?.isHidden == false)
        #expect(LightEntity.fetch(byId: "light.gone", in: context)?.isHidden == true)
        let tiles = try context.fetch(FetchDescriptor<HomeTile>(sortBy: [SortDescriptor(\.sortOrder)]))
        #expect(tiles.map(\.entityId) == ["light.old", "light.gone"])
    }

    @Test func handleRegistryUpdated_entityIdChanged_movesEntityAndTile() throws {
        service.flushBufferedEvents()

        service.handleRegistryUpdated(renameEvent())

        #expect(try storedIds() == ["light.new"])
        #expect(try homeTileIds() == ["light.new"])
        #expect(!context.hasChanges)
        #expect(renamed.ids == ["light.gone"])
    }

    /// The new id can already be stored, when its state arrived before the rename was applied.
    @Test func handleRegistryUpdated_newIdAlreadyStored_keepsOneEntityWithHiddenFlag() throws {
        service.flushBufferedEvents()
        LightEntity.fetch(byId: "light.gone", in: context)?.isHidden = true
        context.insert(LightEntity(entityId: "light.new", name: "New", state: .on))
        try context.save()

        service.handleRegistryUpdated(renameEvent())

        #expect(try storedIds() == ["light.new"])
        #expect(LightEntity.fetch(byId: "light.new", in: context)?.isHidden == true)
        #expect(try homeTileIds() == ["light.new"])
    }

    @Test func handleRegistryUpdated_entityIdChangedDuringSync_appliesOnceTheSnapshotLands() async throws {
        service.handleRegistryUpdated(renameEvent())
        await service.applySyncPayload(try payload(states: ["light.gone"], registry: ["id1": "light.gone"]))
        service.flushBufferedEvents()

        #expect(try storedIds() == ["light.new"])
        #expect(try homeTileIds() == ["light.new"])
    }

    // MARK: - Server state

    @Test func isFullyLoaded_onlyWhenRunningWithEverythingLoaded() {
        func isFullyLoaded(_ config: [String: Any]) -> Bool {
            HADataSyncService.isFullyLoaded(HAData(value: config))
        }

        #expect(isFullyLoaded(["state": "RUNNING", "recovery_mode": false, "safe_mode": false]))
        #expect(!isFullyLoaded(["state": "STARTING", "recovery_mode": false, "safe_mode": false]))
        #expect(!isFullyLoaded(["state": "RUNNING", "recovery_mode": true, "safe_mode": false]))
        #expect(!isFullyLoaded(["state": "RUNNING", "recovery_mode": false, "safe_mode": true]))
        #expect(!isFullyLoaded([:]))
    }

    // MARK: - Helpers

    private func storedIds() throws -> [String] {
        try context.fetch(FetchDescriptor<LightEntity>()).map(\.entityId)
    }

    private func homeTileIds() throws -> [String] {
        try context.fetch(FetchDescriptor<HomeTile>()).map(\.entityId)
    }

    private func registryEvent(action: String) -> HAResponseEvent {
        HAResponseEvent(
            type: "entity_registry_updated",
            timeFired: Date(),
            data: ["action": action, "entity_id": "light.gone"],
            origin: .local,
            context: .init(id: "", userId: nil, parentId: nil)
        )
    }

    private func renameEvent() -> HAResponseEvent {
        HAResponseEvent(
            type: "entity_registry_updated",
            timeFired: Date(),
            data: ["action": "update", "entity_id": "light.new", "old_entity_id": "light.gone"],
            origin: .local,
            context: .init(id: "", userId: nil, parentId: nil)
        )
    }

    private func payload(
        states: [String], registry: [String: String]
    ) throws -> HADataSyncService.SyncPayload {
        try payload(states: states, entries: registry.map { ["id": $0, "entity_id": $1] })
    }

    private func payload(
        states: [String] = ["light.lamp"], registered: [String]?, isServerFullyLoaded: Bool = true
    ) throws -> HADataSyncService.SyncPayload {
        try payload(
            states: states, entries: registered?.map { ["entity_id": $0] }, isServerFullyLoaded: isServerFullyLoaded
        )
    }

    private func payload(
        states: [String], entries: [[String: String]]?, isServerFullyLoaded: Bool = true
    ) throws -> HADataSyncService.SyncPayload {
        HADataSyncService.SyncPayload(
            entities: try states.map {
                try HAEntity(
                    entityId: $0, domain: "light", state: "on", lastChanged: Date(), lastUpdated: Date(),
                    attributes: [:], context: .init(id: "", userId: nil, parentId: nil)
                )
            },
            areaMappings: [],
            deviceMappings: [],
            hiddenEntityIds: nil,
            areaSortOrder: [:],
            areaIcons: [:],
            areaTemperatureEntityIds: [:],
            areaHumidityEntityIds: [:],
            areaMappingsFetchSucceeded: false,
            floors: nil,
            floorSortOrder: [:],
            areaFloorIds: [:],
            iconTranslations: nil,
            entityRegistry: entries.flatMap { EntityRegistrySnapshot.decode(HAData(value: $0)) },
            isServerFullyLoaded: isServerFullyLoaded
        )
    }
}

@MainActor
private final class RenamedIds {
    var ids: [String] = []
}
