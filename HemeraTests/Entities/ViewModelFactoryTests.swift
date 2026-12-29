import Foundation
import SwiftData
import Testing
@testable import Hemera

@MainActor
struct ViewModelFactoryTests {

    // MARK: - Cache Eviction

    @Test
    func makeViewModel_afterBackingModelDeleted_returnsNil() throws {
        let (factory, context) = makeFactory()
        let light = LightEntity(entityId: "light.test", name: "Test", state: .on)
        context.insert(light)
        try context.save()

        // Cache a VM for the entity.
        let cached = factory.makeViewModel(forEntityId: "light.test")
        #expect(cached != nil)

        // Delete the backing model mid-session, then look up again.
        context.delete(light)
        try context.save()

        #expect(factory.makeViewModel(forEntityId: "light.test") == nil)
    }

    /// The new entity has the old one's id, so only the deletion itself can tell the cached VM is dead.
    @Test
    func makeViewModel_afterEntityIsDeletedAndRecreated_showsTheNewEntity() throws {
        let (factory, context) = makeFactory()
        let area = AreaEntity(areaId: "kitchen", name: "Kitchen")
        let old = LightEntity(entityId: "light.test", name: "Old", state: .on)
        context.insert(area)
        context.insert(old)
        old.area = area
        try context.save()
        _ = factory.makeViewModel(forEntityId: "light.test")

        context.delete(old)
        try context.save()
        let new = LightEntity(entityId: "light.test", name: "New", state: .on)
        context.insert(new)
        new.area = area
        try context.save()

        #expect(factory.makeViewModel(forLiveEntityId: "light.test")?.name == "New")
        #expect(factory.makeViewModel(forEntityId: "light.test")?.name == "New")
        #expect(factory.makeViewModels(for: area).map(\.name) == ["New"])
    }

    @Test
    func makeViewModel_forLiveEntity_returnsSameCachedInstance() throws {
        let (factory, context) = makeFactory()
        let light = LightEntity(entityId: "light.test", name: "Test", state: .on)
        context.insert(light)
        try context.save()

        let first = factory.makeViewModel(forEntityId: "light.test")
        let second = factory.makeViewModel(forEntityId: "light.test")

        #expect(first != nil)
        #expect((first as AnyObject) === (second as AnyObject))
    }

    @Test
    func makeViewModel_cachedLookup_probesOnlyTheOwningDomain() throws {
        let (factory, context) = makeFactory()
        let light = LightEntity(entityId: "light.test", name: "Test", state: .on)
        context.insert(light)
        try context.save()

        // Register a second domain whose existence probe records every call.
        let otherDomainProbes = CallCounter()
        factory.register(
            ViewModelFactory.Registration(
                domain: "switch",
                makeViewModelsForArea: { _ in [] },
                makeViewModelForEntityId: { _, _ in nil },
                entityExists: { _, _ in
                    otherDomainProbes.count += 1
                    return false
                }
            )
        )

        // First call caches; second call re-validates the cached VM.
        _ = factory.makeViewModel(forEntityId: "light.test")
        _ = factory.makeViewModel(forEntityId: "light.test")

        // The light lookup must target only the "light" registration, never fan out
        // to the "switch" one.
        #expect(otherDomainProbes.count == 0)
    }

    /// The cache-miss path must target the owning domain too, not try every registration in turn.
    @Test
    func makeViewModel_cacheMiss_buildsOnlyFromTheOwningDomain() throws {
        let (factory, _) = makeFactory()
        let otherDomainBuilds = CallCounter()
        factory.register(
            ViewModelFactory.Registration(
                domain: "switch",
                makeViewModelsForArea: { _ in [] },
                makeViewModelForEntityId: { _, _ in
                    otherDomainBuilds.count += 1
                    return nil
                },
                entityExists: { _, _ in false }
            )
        )

        #expect(factory.makeViewModel(forEntityId: "light.absent") == nil)
        #expect(factory.makeViewModel(forEntityId: "fan.unregistered") == nil)

        #expect(otherDomainBuilds.count == 0)
    }

    // MARK: - Helpers

    private func makeFactory() -> (ViewModelFactory, ModelContext) {
        let schema = Schema([LightEntity.self, AreaEntity.self])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try! ModelContainer(for: schema, configurations: config)
        let context = container.mainContext
        let factory = ViewModelFactory(context: context, container: container)
        factory.register(LightCardViewModel.registration(controller: StubLightControlling()))
        return (factory, context)
    }
}

@MainActor
private final class CallCounter {
    var count = 0
}

@MainActor
private final class StubLightControlling: LightControlling {
    func setLight(_ id: String, on: Bool) async {}
    func setBrightness(_ id: String, to brightness: Int) async {}
    func setColorTemp(_ id: String, to mireds: Int) async {}
    func setHSColor(_ id: String, hue: Double, saturation: Double) async {}
}
