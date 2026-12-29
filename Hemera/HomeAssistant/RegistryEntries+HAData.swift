import Foundation
import HAKit

// `nil` for a non-list response: a shape we can't read is a failed fetch, not an empty registry.

extension AreaRegistryEntry {

    init?(haData: HAData) {
        guard case let .dictionary(dict) = haData,
              let areaId = dict["area_id"] as? String,
              let name = dict["name"] as? String
        else { return nil }

        self.init(
            areaId: areaId,
            name: name,
            floorId: dict["floor_id"] as? String,
            icon: dict["icon"] as? String,
            temperatureEntityId: dict["temperature_entity_id"] as? String,
            humidityEntityId: dict["humidity_entity_id"] as? String
        )
    }

    /// Decodes `config/area_registry/list`, preserving registry order.
    static func decodeList(_ haData: HAData) -> [AreaRegistryEntry]? {
        guard case let .array(entries) = haData else { return nil }
        return entries.compactMap(AreaRegistryEntry.init(haData:))
    }
}

extension FloorRegistryEntry {

    init?(haData: HAData) {
        guard case let .dictionary(dict) = haData,
              let floorId = dict["floor_id"] as? String,
              let name = dict["name"] as? String
        else { return nil }

        self.init(floorId: floorId, name: name, level: dict["level"] as? Int)
    }

    static func decodeList(_ haData: HAData) -> [FloorRegistryEntry]? {
        guard case let .array(entries) = haData else { return nil }
        return entries.compactMap(FloorRegistryEntry.init(haData:))
    }
}

/// Maps an entity to its parent device from the HA entity registry.
struct DeviceMapping: Sendable {
    let entityId: String
    let deviceId: String
    /// The entity's own name without the device's, as HA's device page shows it: `name ?? original_name`.
    var entityName: String? = nil
}

/// The slice of the entity registry Hemera reads, for syncing and for the Suggested Home.
struct EntityRegistrySnapshot: Sendable {
    /// Every registered entity, including disabled ones and ones whose integration isn't loaded.
    let entityIds: Set<String>
    /// Keyed by the entry's permanent `id`, which stays when the user changes the entity id.
    let entityIdsByRegistryId: [String: String]
    let deviceMappings: [DeviceMapping]
    let hiddenEntityIds: Set<String>
    /// `entityId → areaId` for entities Home Assistant pins to an area directly, rather than via their device.
    let entityAreaIds: [String: String]
    /// An `entity_category` (config or diagnostic) marks a setting or a diagnostic, not a control.
    let categorizedEntityIds: Set<String>
    /// A null `original_name` is how Home Assistant marks the entity that represents its device.
    let mainEntityIds: Set<String>

    static func decode(_ haData: HAData) -> EntityRegistrySnapshot? {
        guard case let .array(entries) = haData else { return nil }

        var entityIds: Set<String> = []
        var entityIdsByRegistryId: [String: String] = [:]
        var deviceMappings: [DeviceMapping] = []
        var hiddenEntityIds: Set<String> = []
        var entityAreaIds: [String: String] = [:]
        var categorizedEntityIds: Set<String> = []
        var mainEntityIds: Set<String> = []
        for entry in entries {
            guard case let .dictionary(dict) = entry,
                  let entityId = dict["entity_id"] as? String
            else { continue }
            entityIds.insert(entityId)
            if let registryId = dict["id"] as? String {
                entityIdsByRegistryId[registryId] = entityId
            }
            if let deviceId = dict["device_id"] as? String {
                let entityName = dict["name"] as? String ?? dict["original_name"] as? String
                deviceMappings.append(DeviceMapping(entityId: entityId, deviceId: deviceId, entityName: entityName))
            }
            if let areaId = dict["area_id"] as? String {
                entityAreaIds[entityId] = areaId
            }
            // `hidden_by` is a non-null string ("user"/"integration") when hidden.
            if dict["hidden_by"] as? String != nil {
                hiddenEntityIds.insert(entityId)
            }
            if dict["entity_category"] as? String != nil {
                categorizedEntityIds.insert(entityId)
            }
            if dict["original_name"] as? String == nil {
                mainEntityIds.insert(entityId)
            }
        }
        return EntityRegistrySnapshot(
            entityIds: entityIds,
            entityIdsByRegistryId: entityIdsByRegistryId,
            deviceMappings: deviceMappings,
            hiddenEntityIds: hiddenEntityIds,
            entityAreaIds: entityAreaIds,
            categorizedEntityIds: categorizedEntityIds,
            mainEntityIds: mainEntityIds
        )
    }
}

/// Maps a device to its area. Entities with no area of their own inherit it.
struct DeviceRegistryEntry: Sendable {
    let deviceId: String
    let areaId: String?

    init(deviceId: String, areaId: String?) {
        self.deviceId = deviceId
        self.areaId = areaId
    }

    /// The device id arrives as `id`, not `device_id`, in `config/device_registry/list`.
    init?(haData: HAData) {
        guard case let .dictionary(dict) = haData,
              let deviceId = dict["id"] as? String
        else { return nil }

        self.init(deviceId: deviceId, areaId: dict["area_id"] as? String)
    }

    static func decodeList(_ haData: HAData) -> [DeviceRegistryEntry]? {
        guard case let .array(entries) = haData else { return nil }
        return entries.compactMap(DeviceRegistryEntry.init(haData:))
    }
}
