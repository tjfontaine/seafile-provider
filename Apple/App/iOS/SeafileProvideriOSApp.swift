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
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskID, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            scheduleBackgroundRefresh()
            let work = Task {
                guard let accounts = try? AppGroup.accounts.loadIfPresent() else { return }
                for a in accounts {
                    await DomainController.signal(a)
                }
            }
            refresh.expirationHandler = { work.cancel() }
            Task {
                await work.value
                refresh.setTaskCompleted(success: !work.isCancelled)
            }
        }
    }

    static func scheduleBackgroundRefresh() {
        let req = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(req)
    }
}
