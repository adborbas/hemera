import Foundation
import HAKit
import HemeraLog
import SwiftData
import SwiftUI

@MainActor
protocol ConnectionRetrying: AnyObject {
    func retryConnection()
}

@MainActor
protocol ServerURLChanging: AnyObject {
    func changeServerURL(to url: URL) async throws
}

/// Manages session lifecycle: HA connections, demo sessions, and teardown.
///
/// Pure wiring — creates session-scoped objects and registers them on ServiceLocator.
/// No presentation knowledge.
@MainActor
final class SessionManager: ConnectionRetrying, ServerURLChanging {

    // Session-scoped (nil when not authenticated / no demo)
    private(set) var connectionManager: HAConnectionManager?
    private var syncService: HADataSyncService?
    private var demoContainer: ModelContainer?
    private var serverURLHolder: ServerURLHolder?

    private var isResyncing = false
    private var wasBackgrounded = false
    private var authState: AuthState
    /// Set by a login from the Welcome screen, and spent by that session's first successful sync.
    private var suggestsHome = false

    private let authManager: any AuthManaging
    private weak var router: AppRouter?
    private let container: ModelContainer
    private let storage: Storage

    init(authManager: some AuthManaging, router: AppRouter, container: ModelContainer, storage: Storage) {
        self.authManager = authManager
        self.router = router
        self.container = container
        self.storage = storage
        self.authState = authManager.state

        // Register onChange handler (SessionManager registers FIRST for ordering guarantee)
        authManager.addOnChangeHandler { [weak self] state, _ in
            guard let self else { return }
            let previousState = self.authState
            self.authState = state
            switch state {
            case .authenticated:
                self.suggestsHome = previousState == .unauthenticated
                self.startSession()
            case .unauthenticated:
                self.tearDownSession()
            case .sessionExpired:
                self.stopSession()
            }
        }

    }

    /// Call after ServiceLocator is configured to start the session for returning users.
    func startIfAuthenticated() {
        if authManager.state == .authenticated {
            Log.info("Resuming session for returning user")
            startSession()
        }
    }

    /**
     Re-points the live session at a different address for the same instance.

     Deliberately not a teardown + restart: `tearDownSession()` calls `wipeLocalData()`, which
     would delete the user's Home layout. Only the URL and the socket change here.
    */
    func changeServerURL(to url: URL) async throws {
        try await authManager.updateServerURL(to: url)
        serverURLHolder?.update(to: url)
        retryConnection()
    }

    /// Re-attempts the WebSocket connection (e.g. after a timeout).
    func retryConnection() {
        Log.info("Retrying WebSocket connection")
        connectionManager?.disconnect()
        connectionManager?.connect()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            wasBackgrounded = true
        case .active:
            // Only resync after a true background trip. Brief `.inactive`
            // transitions (Notification Center, Control Center, incoming
            // calls) shouldn't trigger a full refetch.
            guard wasBackgrounded else { return }
            wasBackgrounded = false
            resyncIfNeeded()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    /// Starts a demo session with simulated data — no HA connection needed.
    ///
    /// Uses an in-memory `ModelContainer` so demo data never persists to disk.
    /// If the app is terminated during demo mode, no cleanup is needed on next launch.
    func startDemoSession() {
        Log.info("Starting demo session")

        let demoConfig = ModelConfiguration(isStoredInMemoryOnly: true)
        guard let demoContainer = try? ModelContainer(for: AppEnvironment.createSchema(), configurations: demoConfig) else {
            Log.error("Failed to create in-memory demo container — aborting demo session")
            return
        }
        self.demoContainer = demoContainer
        let demoContext = demoContainer.mainContext

        DemoDataProvider.seedDemoData(into: demoContext)
        let demoController = DemoController(context: demoContext)
        let factory = ViewModelFactory(context: demoContext, container: demoContainer)
        factory.registerAllDomains(
            lightController: demoController,
            coverController: demoController,
            sceneController: demoController,
            scriptController: demoController,
            switchController: demoController,
            buttonController: demoController,
            automationController: demoController,
            climateController: demoController,
            vacuumController: demoController
        )
        let demoStorage = SwiftDataStorage(context: demoContext)
        let tileRepo = SwiftDataHomeTileRepository(storage: demoStorage)

        let errorNotifier = ErrorNotifier()
        let resync: () async -> Void = { }

        ServiceLocator.shared.session = Session(
            container: demoContainer,
            connectionStatusProvider: DemoConnectionStatusProvider(),
            homeTileRepository: tileRepo,
            viewModelFactory: factory,
            feedResolver: makeFeedResolver(
                context: demoContext,
                homeTileRepository: tileRepo,
                viewModelFactory: factory,
                errorNotifier: errorNotifier,
                resync: resync
            ),
            homeProfile: HomeProfile(homeName: "Hemera Home"),
            mainContext: demoContext,
            restClient: DemoRESTClient(),
            errorNotifier: errorNotifier,
            resync: resync,
            sensorHistoryProvider: DemoSensorHistoryProvider()
        )
    }

    /// Tears down the demo session — the in-memory container is simply discarded.
    func tearDownDemoSession() {
        Log.info("Tearing down demo session")
        clearServiceLocator()
        demoContainer = nil
    }

    /// Runs once per session, and only after a login from the Welcome screen onto an empty Home.
    func fillSuggestedHomeIfNeeded(_ payload: HADataSyncService.SyncPayload?) {
        // A failed sync, or one without the registry, leaves the suggestion for the retry.
        guard suggestsHome, let payload, let registry = payload.entityRegistry else { return }
        suggestsHome = false
        let homeTileRepository = SwiftDataHomeTileRepository(storage: storage)
        guard !homeTileRepository.hasAnyHomeTile() else { return }

        let states = Dictionary(payload.entities.map { ($0.entityId, $0.state) }, uniquingKeysWith: { _, new in new })
        let tiles = SuggestedHome.tiles(areas: storage.areas(), states: states, registry: registry)
        for tile in tiles {
            homeTileRepository.addToHome(entityId: tile.entityId)
        }
        homeTileRepository.commitHomeTileLayout(tiles.enumerated().map { ($1.entityId, $0, $1.size) })
        Log.info("Filled Home with a Suggested Home of \(tiles.count) tiles")
    }
}

// MARK: - Resync

private extension SessionManager {

    func resyncIfNeeded() {
        Task { await performResync() }
    }

    func performResync() async {
        guard syncService != nil, !isResyncing else { return }
        isResyncing = true
        defer { isResyncing = false }
        await syncService?.resync()
    }
}

// MARK: - Session Lifecycle

private extension SessionManager {

    func startSession() {
        guard let creds = authManager.credentials else { return }
        Log.info("Starting session for \(creds.serverURL.host() ?? "unknown")")

        let tokenProvider: @Sendable () async throws -> String = { [authManager] in
            try await authManager.validAccessToken()
        }

        let errorNotifier = ErrorNotifier()
        let urlHolder = ServerURLHolder(creds.serverURL)
        serverURLHolder = urlHolder
        let connectionManager = HAConnectionManager(
            urlProvider: { urlHolder.current },
            tokenProvider: tokenProvider
        )
        let serviceCaller = HAServiceCaller(connection: connectionManager.connection)
        let restClient = HARESTClient(
            urlProvider: { urlHolder.current },
            tokenProvider: tokenProvider
        )

        let factory = ViewModelFactory(context: container.mainContext, container: container)
        factory.registerAllDomains(
            lightController: LightController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            coverController: CoverController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            sceneController: SceneController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            scriptController: ScriptController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            switchController: SwitchController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            buttonController: ButtonController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            automationController: AutomationController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            climateController: ClimateController(serviceCaller: serviceCaller, errorNotifier: errorNotifier),
            vacuumController: VacuumController(serviceCaller: serviceCaller, errorNotifier: errorNotifier)
        )
        let tileRepo = SwiftDataHomeTileRepository(storage: storage)

        let syncService = HADataSyncService(
            connectionManager: connectionManager,
            mainContext: container.mainContext,
            entityRegistry: .shared,
            errorNotifier: errorNotifier,
            iconResolver: .shared,
            onEntityRenamed: { [weak factory] oldId in factory?.evict(entityId: oldId) },
            onSyncComplete: { [weak self] payload in
                self?.isResyncing = false
                self?.fillSuggestedHomeIfNeeded(payload)
                self?.router?.sessionReady(succeeded: payload != nil)
            }
        )

        self.connectionManager = connectionManager
        self.syncService = syncService
        // Block scene-phase / reconnect resyncs from racing the initial sync.
        // Cleared by `onSyncComplete` above.
        isResyncing = true

        connectionManager.onReconnect = { [weak self] in
            self?.resyncIfNeeded()
        }

        let resync: () async -> Void = { [weak self] in await self?.performResync() }
        let homeProfile = HomeProfile()

        ServiceLocator.shared.session = Session(
            container: container,
            connectionStatusProvider: connectionManager,
            homeTileRepository: tileRepo,
            viewModelFactory: factory,
            feedResolver: makeFeedResolver(
                context: container.mainContext,
                homeTileRepository: tileRepo,
                viewModelFactory: factory,
                errorNotifier: errorNotifier,
                resync: resync
            ),
            homeProfile: homeProfile,
            mainContext: container.mainContext,
            restClient: restClient,
            errorNotifier: errorNotifier,
            resync: resync,
            sensorHistoryProvider: SensorHistoryService(connectionManager: connectionManager)
        )

        connectionManager.connect()
        syncService.start()
        Task { await homeProfile.load(over: connectionManager.connection, baseURL: urlHolder.current) }
        Log.info("Session started — WebSocket connecting")
    }

    func tearDownSession() {
        stopSession()
        wipeLocalData()
    }

    func stopSession() {
        Log.info("Stopping session")
        connectionManager?.disconnect()
        connectionManager = nil
        syncService = nil
        serverURLHolder = nil
        isResyncing = false
        wasBackgrounded = false
        suggestsHome = false
        clearServiceLocator()
    }

    func makeFeedResolver(
        context: ModelContext,
        homeTileRepository: any HomeTileRepository,
        viewModelFactory: ViewModelFactory,
        errorNotifier: ErrorNotifier,
        resync: @escaping () async -> Void
    ) -> FeedResolver {
        let sl = ServiceLocator.shared
        let resolver = FeedResolver()
        let floors = FloorsAndAreas(context: context)
        let areas = AreasViewModel(
            homeTileRepository: homeTileRepository,
            viewModelFactory: viewModelFactory,
            demoCoordinator: sl.demoCoordinator,
            authManager: authManager,
            store: sl.settingsStore,
            errorNotifier: errorNotifier,
            connectionRetrier: self,
            resync: resync
        )
        resolver.registerBuiltInFeeds(
            home: CuratedHomeViewModel(
                homeTileRepository: homeTileRepository,
                viewModelFactory: viewModelFactory,
                authManager: authManager,
                demoCoordinator: sl.demoCoordinator,
                errorNotifier: errorNotifier,
                connectionRetrier: self,
                resync: resync
            ),
            areas: areas,
            floors: floors
        )
        resolver.registerEntityFeeds(
            context: context,
            viewModelFactory: viewModelFactory,
            homeTileRepository: homeTileRepository,
            authManager: authManager,
            isDemoMode: sl.demoCoordinator.isActive
        )
        return resolver
    }

    func clearServiceLocator() {
        ServiceLocator.shared.session = nil
    }

    func wipeLocalData() {
        let context = container.mainContext
        for entityType in AppEnvironment.allModelTypes {
            do {
                try context.delete(model: entityType)
            } catch {
                Log.error("Failed to delete \(entityType) during wipe", cause: error)
            }
        }
        do {
            try context.save()
        } catch {
            Log.error("Failed to save after wiping local data", cause: error)
        }
    }
}
