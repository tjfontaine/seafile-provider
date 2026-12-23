import BackgroundTasks

@main
struct SeafileProvideriOSApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    static var refreshTaskID: String { AppGroup.bundlePrefix + ".refresh" }

    init() {
        Self.registerBackgroundRefresh()
    }

    var body: some Scene {
        WindowGroup {
            iOSRootView(model: model)
                .task {
                    model.notifier.install(model: model)
                    model.launched()
                }
                .onOpenURL { url in
                    switch AppURL.parse(url) {
                    case .signIn(let id):
                        if let a = model.accounts.first(where: { $0.id == id }) { model.showSignIn(a) } else { model.reopen() }
                    case .open:
                        model.reopen()
                    case nil:
                        break
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        model.watcher.pollNow()
                        Task { await model.checkSetup() }
                    case .background:
                        Self.scheduleBackgroundRefresh()
                    default:
                        break
                    }
                }
        }
    }

    private static func registerBackgroundRefresh() {
        // The launch handler inherits App's MainActor; nil selects a private queue.
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskID, using: .main) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            scheduleBackgroundRefresh()
            let work = Task {
                guard !Task.isCancelled else { return false }
                do {
                    let accounts = try AppGroup.accounts.loadIfPresent() ?? []
                    var success = true
                    for account in accounts {
                        guard !Task.isCancelled else { return false }
                        if await !DomainController.signal(account) { success = false }
                    }
                    return success
                } catch {
                    return false
                }
            }
            // Expiration can arrive off the launch queue. Only capture the task handle.
            refresh.expirationHandler = { @Sendable in work.cancel() }
            Task {
                let success = await work.value
                refresh.setTaskCompleted(success: success && !work.isCancelled)
            }
        }
    }

    static func scheduleBackgroundRefresh() {
        let req = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }
}
