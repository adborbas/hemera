import Foundation
import SwiftData
import SwiftUI

/// Creates `EntityCardViewModel` instances using registered domain factories.
///
/// Entity domains register their VM creation logic via `register(_:)`.
/// This eliminates the need to modify this class when adding new entity types —
/// each domain owns its own registration.
///
/// Caches VMs by entityId for the factory's lifetime (session-scoped). The
/// same `entityId` always returns the same VM instance — preserving ephemeral
/// interaction state (pending values, cooldowns) across view re-renders.
@MainActor
final class ViewModelFactory {

    /// A pair of closures that create ViewModels for a single entity domain.
    struct Registration {
        /// The Home Assistant domain string this registration owns (e.g. `"light"`).
        let domain: String
        /// Creates all ViewModels for entities of this domain within an area.
        let makeViewModelsForArea: @MainActor (AreaEntity) -> [any EntityCardViewModel]
        /// Creates a ViewModel for a single entity by ID, if it exists in storage.
        let makeViewModelForEntityId: @MainActor (String, ModelContext) -> (any EntityCardViewModel)?
        /// Whether an entity of this domain with the given ID still exists in storage.
        /// A cheap existence probe that does not allocate a ViewModel.
        let entityExists: @MainActor (String, ModelContext) -> Bool
    }

    private var registrations: [Registration] = []
    private var registrationsByDomain: [String: Registration] = [:]
    private var cache: [String: any EntityCardViewModel] = [:]
    private let context: ModelContext
    /// Retains the container so its entities stay valid as long as this factory (and any VMs it created) are alive.
    /// In production the container is app-scoped and never released; in demo mode this prevents premature deallocation
    /// when `SessionManager.tearDownDemoSession()` drops its own reference.
    private let container: ModelContainer
    private nonisolated(unsafe) var saveObserver: (any NSObjectProtocol)?

    init(context: ModelContext, container: ModelContainer) {
        self.context = context
        self.container = container

        // An entity recreated under the same id would otherwise get the VM of the deleted one.
        saveObserver = NotificationCenter.default.addObserver(
            forName: ModelContext.didSave,
            object: context,
            queue: nil
        ) { [weak self] notification in
            let key = ModelContext.NotificationKey.deletedIdentifiers.rawValue
            guard let deleted = notification.userInfo?[key] as? [PersistentIdentifier], !deleted.isEmpty else { return }
            MainActor.assumeIsolated { self?.evictDeletedEntities() }
        }
    }

    deinit {
        if let saveObserver {
            NotificationCenter.default.removeObserver(saveObserver)
        }
    }

    /// Registers a domain's ViewModel factory.
    func register(_ registration: Registration) {
        registrations.append(registration)
        registrationsByDomain[registration.domain] = registration
    }

    /// Registers all built-in entity domain factories.
    ///
    /// Consolidates domain registration so adding a new entity type requires a single-line addition here.
    func registerAllDomains(
        lightController: some LightControlling,
        coverController: some CoverControlling,
        sceneController: some SceneControlling,
        scriptController: some ScriptControlling,
        switchController: some SwitchControlling,
        buttonController: some ButtonControlling,
        automationController: some AutomationControlling,
        climateController: some ClimateControlling,
        vacuumController: some VacuumControlling
    ) {
        register(LightCardViewModel.registration(controller: lightController))
        register(CoverCardViewModel.registration(controller: coverController))
        register(SceneCardViewModel.registration(controller: sceneController))
        register(ScriptCardViewModel.registration(controller: scriptController))
        register(BinarySensorCardViewModel.registration())
        register(SwitchCardViewModel.registration(controller: switchController))
        register(ButtonCardViewModel.registration(controller: buttonController))
        register(AutomationCardViewModel.registration(controller: automationController))
        register(ClimateCardViewModel.registration(controller: climateController))
        register(VacuumCardViewModel.registration(controller: vacuumController))
    }

    // MARK: - Area-Level VM Creation

    /// Creates all entity card view models for an area, looking up each by entityId
    /// through the cache so the same VM instance is reused across rebuilds.
    func makeViewModels(for area: AreaEntity) -> [any EntityCardViewModel] {
        registrations.flatMap { registration in
            registration.makeViewModelsForArea(area).map { fresh in
                cachedOrAdopt(fresh)
            }
        }
    }

    // MARK: - Entity-Level VM Creation

    /// Returns the cached VM for the entity, or creates one by looking it up in storage.
    func makeViewModel(forEntityId entityId: String) -> (any EntityCardViewModel)? {
        if let cached = cache[entityId] {
            /**
             Re-confirm the backing @Model still exists before returning the cached
             VM; if the entity was deleted mid-session, drop the stale VM so callers
             never touch an invalidated @Model. The cached instance is still returned
             for live entities, preserving ephemeral interaction state.
             */
            if entityExists(entityId) { return cached }
            cache[entityId] = nil
        }
        guard let registration = registrationsByDomain[Self.domain(of: entityId)],
              let vm = registration.makeViewModelForEntityId(entityId, context)
        else { return nil }
        cache[entityId] = vm
        return vm
    }

    /// For callers that hold the live model, so a cache hit skips the existence fetch.
    func makeViewModel(forLiveEntityId entityId: String) -> (any EntityCardViewModel)? {
        cache[entityId] ?? makeViewModel(forEntityId: entityId)
    }

    /// Drops the VM of an entity whose id changed, so an entity that takes over the old id gets its own.
    func evict(entityId: String) {
        cache[entityId] = nil
    }

    private func evictDeletedEntities() {
        cache = cache.filter { entityExists($0.key) }
    }

    /// Whether the entity backing a cached VM still exists in storage. Targets the
    /// single registration owning the id's domain (HA ids are `"<domain>.<object>"`)
    /// so the probe is one cheap fetch, not a fan-out across every domain.
    private func entityExists(_ entityId: String) -> Bool {
        guard let registration = registrationsByDomain[Self.domain(of: entityId)] else { return false }
        return registration.entityExists(entityId, context)
    }

    /// HA ids are `"<domain>.<object>"`.
    private static func domain(of entityId: String) -> String {
        String(entityId.prefix { $0 != "." })
    }

    /// If a VM for this entityId is already cached, return the cached instance;
    /// otherwise adopt the freshly-built one.
    private func cachedOrAdopt(_ fresh: any EntityCardViewModel) -> any EntityCardViewModel {
        if let cached = cache[fresh.id] { return cached }
        cache[fresh.id] = fresh
        return fresh
    }

    // MARK: - Card Tap

    /// Dispatches a card tap. Returns the card VM if the entity has an
    /// overlay (the view should present it); returns `nil` when the entity
    /// is unavailable or its primary action was invoked in place.
    func handleCardTap(entityId: String) -> (any EntityCardViewModel)? {
        guard let vm = makeViewModel(forEntityId: entityId), vm.isAvailable else { return nil }
        if vm.hasOverlay {
            return vm
        }
        vm.performPrimaryAction()
        return nil
    }
}
