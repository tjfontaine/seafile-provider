/// Notifications, sparingly (finding 109; owner decision 2026-12-18): signed out, kept copies (batched),
/// uploads that need someone, imports that end. Never routine sync. What to send is decided in Core
/// (NotificationPolicy, tested); this only asks permission, delivers and handles the buttons.
/// Permission is asked at the end of setup, never at launch.
/// VERIFY-ON-MAC (handoff VERIFY 59).
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let policyKey = "notificationPolicy"
    static let actionButton = "seafile.notice.action"
    private var policy: NotificationPolicy
    private weak var model: AppModel?

    override init() {
        policy = UserDefaults.standard.data(forKey: Self.policyKey).flatMap { try? JSONDecoder().decode(NotificationPolicy.self, from: $0) } ?? NotificationPolicy()
        super.init()
        scheduleDue() // a batch saved by the last run is still sent
    }

    func install(model: AppModel) {
        self.model = model
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // one category per action, with stable ids (finding 155), so each notification shows the right button
        center.setNotificationCategories(Set(UserNotice.categories.map { c in
            UNNotificationCategory(identifier: c.id, actions: [UNNotificationAction(identifier: Self.actionButton, title: c.button, options: [.foreground])],
                                   intentIdentifiers: [])
        }))
    }

    /// At the end of setup (Done): the system asks once; later calls change nothing.
    func requestPermission() {
        // the completion-handler forms: the center and requests aren't Sendable
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { AppModel.log.error("notifications: permission request failed: \(Redact.code(error), privacy: .public)") }
            AppModel.log.info("notifications: allowed \(granted, privacy: .public)")
        }
    }

    /// Called with every new status snapshot.
    func statusChanged(account: AccountConfig, snapshot: StatusSnapshot) {
        let before = policy.nextDue
        let notices = policy.update(accountID: account.id, accountName: account.displayName, snapshot: snapshot)
        save()
        for n in notices { deliver(n) }
        if policy.nextDue != before, let due = policy.nextDue {
            AppModel.log.notice("notifications: kept copies waiting, due in \(Int(due.timeIntervalSinceNow)) s")
        }
        scheduleDue()
    }

    /// A batch of kept copies goes out when its window ends, whether or not anything else changes then
    /// (finding 163).
    private var dueTask: Task<Void, Never>?
    private func scheduleDue() {
        dueTask?.cancel()
        guard let due = policy.nextDue else { dueTask = nil; return }
        dueTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow) + 1))
            guard !Task.isCancelled, let self else { return }
            let notices = self.policy.due()
            self.save()
            for n in notices { self.deliver(n) }
            self.scheduleDue()
        }
    }

    func importEnded(_ job: ImportJob) {
        guard let outcome = job.outcome, outcome != .cancelled else { return }
        deliver(NotificationPolicy.importNotice(accountID: job.accountID, jobID: job.id, folder: job.displayName, library: job.libraryName,
                                                files: job.filesDone, stopped: outcome == .failed, reason: job.lastError,
                                                skipped: job.skippedSummary)) // 255
    }

    /// Free Up Space's outcome, at once. Without permission it isn't shown; the panel's result row and
    /// the progress line are the fallback, and the log says so.
    func spaceFreed(_ n: UserNotice) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            Task { @MainActor in
                if !allowed { AppModel.log.notice("notifications: not allowed; free up space result in the panel only") }
                self.deliver(n)
            }
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(policy) { UserDefaults.standard.set(d, forKey: Self.policyKey) }
    }

    private func deliver(_ n: UserNotice) {
        AppModel.log.notice("notifications: sending \(n.kind.rawValue, privacy: .public) \(n.id, privacy: .public)")
        let c = UNMutableNotificationContent()
        c.title = n.title
        c.body = n.body
        c.threadIdentifier = n.accountID // grouped per account
        // we never remove delivered notifications; a later one with the same id replaces it (finding 155)
        if let cat = n.categoryID { c.categoryIdentifier = cat }
        var info: [String: String] = ["account": n.accountID, "kind": n.kind.rawValue]
        switch n.action {
        case .signIn: info["action"] = "signIn"
        case .showInFinder(let id): info["action"] = "showInFinder"; info["item"] = id
        case .retry(let look): info["action"] = "retry"; info["look"] = look
        case .openApp, nil: info["action"] = "openApp"
        }
        c.userInfo = info
        let request = UNNotificationRequest(identifier: n.id, content: c, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { AppModel.log.error("notifications: not delivered: \(Redact.code(error), privacy: .public)") }
        }
    }

    // MARK: delegate (called off the main actor)

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let info = response.notification.request.content.userInfo as? [String: String] ?? [:]
        Task { @MainActor in
            self.handle(info)
            completionHandler()
        }
    }

    /// Shown even while Seafile's menu is open (the app is then active).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    private func handle(_ info: [String: String]) {
        guard let model, let account = model.accounts.first(where: { $0.id == info["account"] }) else { model?.reopen(); return }
        switch info["action"] {
        case "signIn": model.showSignIn(account)
        case "retry": if let look = info["look"] { model.post(.retry(needsALookID: look), to: account) }
        case "showInFinder":
            if let id = info["item"] { model.reveal(id, in: account) } else { model.show(WindowID.needsALook) }
        default: model.reopen()
        }
    }
}
