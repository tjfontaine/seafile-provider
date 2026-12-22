/// Live transfers and per-account sync status for iPhone and iPad.
struct iOSActivityView: View {
    @Bindable var model: AppModel
    @State private var recentEvents: [(account: AccountConfig, event: ServerActivityEvent)] = []
    @State private var loadingEvents = false

    private var activity: ActivityModel {
        ActivityModel.build(
            accounts: model.accounts,
            status: model.status,
            uploadLines: model.uploads.lines,
            freeingSpace: model.freeingSpace
        )
    }

    var body: some View {
        let data = activity
        NavigationStack {
            Group {
                if model.accounts.isEmpty || (data.isIdle && !data.hasSyncHistory && data.totalNeedsALook == 0) {
                    ContentUnavailableView {
                        Label("All Caught Up", systemImage: "checkmark.circle")
                    } description: {
                        Text(model.accounts.isEmpty
                             ? "Add a Seafile account to see sync activity and transfers here."
                             : "Uploads, downloads, and recent sync status appear here.")
                    } actions: {
                        if !model.accounts.isEmpty {
                            Button("Sync Now") { model.syncNow() }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    List {
                        Section {
                            if data.totalNeedsALook > 0 && data.activeTransfers.isEmpty {
                                Button {
                                    model.selectedTab = .needsALook
                                } label: {
                                    activityHero(data, showChevron: true)
                                }
                                .tint(.primary)
                                .accessibilityHint("Opens Needs a Look")
                            } else {
                                activityHero(data, showChevron: false)
                            }
                        }

                        if !data.activeTransfers.isEmpty {
                            Section("In Progress") {
                                ForEach(data.activeTransfers) { item in
                                    HStack(spacing: 12) {
                                        StatusIconBadge(
                                            symbol: symbol(for: item.kind),
                                            tint: item.kind == .freeingSpace ? .attention : .active,
                                            size: 34
                                        )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title).font(.subheadline.weight(.semibold))
                                            Text(item.detail).font(.caption).secondaryText()
                                            Text(item.accountName).font(.caption2).foregroundStyle(.tertiary)
                                        }
                                        Spacer()
                                        ProgressView().controlSize(.small)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        if data.totalNeedsALook > 0 && !data.activeTransfers.isEmpty {
                            Section("Needs Attention") {
                                Button {
                                    model.selectedTab = .needsALook
                                } label: {
                                    HStack(spacing: 12) {
                                        StatusIconBadge(symbol: "exclamationmark.triangle.fill", tint: .attention, size: 34)
                                        Text(Wording.needsALook(data.totalNeedsALook))
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        Section("Sync Status") {
                            ForEach(data.accountSummaries) { summary in
                                HStack(spacing: 12) {
                                    let rowState = MenuBarState.derive(
                                        accounts: 1,
                                        signedOut: summary.state == .signedOut ? 1 : 0,
                                        needsALook: summary.needsALookCount,
                                        states: [summary.state]
                                    )
                                    AccountAvatar(
                                        name: summary.accountName,
                                        symbol: rowState.panelSymbol,
                                        tint: rowState.tint,
                                        size: 36
                                    )
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(summary.accountName).font(.headline).lineLimit(1)
                                        if let last = summary.lastSync {
                                            Text("Last synced \(RelativeTime.ago(last))")
                                                .font(.caption).secondaryText()
                                        } else {
                                            Text(rowState.title(needsALook: summary.needsALookCount))
                                                .font(.caption).secondaryText()
                                        }
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(summary.pushConnected ? Color.green : Color.primary.mix(with: .clear, by: 0.4))
                                                .frame(width: 6, height: 6)
                                            Text(summary.pushConnected ? "Live push" : "Periodic")
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(summary.pushConnected ? Color.green : Color.primary.mix(with: .clear, by: 0.35))
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(
                                            (summary.pushConnected ? Color.green : Color.secondary).opacity(0.12),
                                            in: Capsule()
                                        )
                                    }
                                    Spacer()
                                    if summary.pendingCount > 0 {
                                        Text("\(summary.pendingCount)")
                                            .font(.caption.monospacedDigit().weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(.quaternary, in: Capsule())
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }

                        if !recentEvents.isEmpty {
                            Section("Recent Changes") {
                                ForEach(recentEvents, id: \.event.id) { entry in
                                    HStack(spacing: 12) {
                                        StatusIconBadge(
                                            symbol: entry.event.symbolName,
                                            tint: entry.event.opType == "delete" || entry.event.opType == "clean-up-trash" ? .attention : .active,
                                            size: 32
                                        )
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(entry.event.displayTitle)
                                                .font(.subheadline.weight(.semibold))
                                                .lineLimit(1)
                                            Text("\(entry.event.displayAction) by \(entry.event.displayAuthor) · \(entry.event.repoName)")
                                                .font(.caption)
                                                .secondaryText()
                                                .lineLimit(1)
                                            if let t = entry.event.time {
                                                Text(RelativeTime.ago(t))
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    .refreshable {
                        model.syncNow()
                        await model.checkSetup()
                        await loadRecentEvents()
                    }
                    .task(id: model.accounts.map(\.id)) {
                        await loadRecentEvents()
                    }
                }
            }
            .navigationTitle("Activity")
            .toolbar {
                if !model.accounts.isEmpty {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            model.syncNow()
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        .accessibilityLabel("Sync Now")
                        Button {
                            model.setPaused(!model.paused)
                        } label: {
                            Image(systemName: model.paused ? "play.circle" : "pause.circle")
                        }
                        .accessibilityLabel(model.paused ? "Resume Syncing" : "Pause Syncing")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func activityHero(_ data: ActivityModel, showChevron: Bool) -> some View {
        let totalPending = data.accountSummaries.reduce(0) { $0 + $1.pendingCount }
        let anySyncing = data.accountSummaries.contains { $0.state == .syncing }
        let hero: (symbol: String, tint: StatusTint, title: String, subtitle: String, rotating: Bool) = {
            if data.totalNeedsALook > 0 && data.activeTransfers.isEmpty {
                return ("exclamationmark.triangle.fill", .attention, Wording.needsALook(data.totalNeedsALook),
                        "Tap to review conflicts or uploads that need your input.", false)
            } else if !data.activeTransfers.isEmpty {
                let count = data.activeTransfers.count
                return ("arrow.triangle.2.circlepath", .active, "Syncing",
                        "\(count) active \(count == 1 ? "item" : "items") across your accounts.", true)
            } else if anySyncing || totalPending > 0 {
                let detail = totalPending > 0
                    ? "\(totalPending) \(totalPending == 1 ? "item" : "items") waiting to finish syncing."
                    : "Keeping your connected accounts up to date."
                return ("arrow.triangle.2.circlepath", .active, "Syncing", detail, true)
            } else {
                return ("checkmark.circle.fill", .ok, "All Caught Up",
                        "Everything across your connected accounts is up to date.", false)
            }
        }()
        HStack(spacing: 14) {
            StatusIconBadge(symbol: hero.symbol, tint: hero.tint, size: 42, rotating: hero.rotating)
            VStack(alignment: .leading, spacing: 3) {
                Text(hero.title).font(.headline)
                Text(hero.subtitle).font(.subheadline).secondaryText()
            }
            Spacer(minLength: 0)
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
    }

    private func loadRecentEvents() async {
        guard !loadingEvents, !model.accounts.isEmpty else { return }
        loadingEvents = true
        defer { loadingEvents = false }
        var combined: [(account: AccountConfig, event: ServerActivityEvent)] = []
        for account in model.accounts where !model.isSignedOut(account) {
            let events = await model.fetchActivities(for: account, limit: 15)
            combined.append(contentsOf: events.map { (account, $0) })
        }
        recentEvents = combined.sorted { ($0.event.time ?? .distantPast) > ($1.event.time ?? .distantPast) }
    }

    private func symbol(for kind: ActivityModel.ActiveTransfer.Kind) -> String {
        switch kind {
        case .upload: "arrow.up.circle.fill"
        case .download: "arrow.down.circle.fill"
        case .freeingSpace: "externaldrive.badge.minus"
        case .operation: "arrow.triangle.2.circlepath.circle.fill"
        }
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Activity – typical") { iOSActivityView(model: PreviewData.typical()) }
#Preview("Activity – empty") { iOSActivityView(model: PreviewData.empty()) }
#Preview("Activity – trouble") { iOSActivityView(model: PreviewData.trouble()) }
#endif
