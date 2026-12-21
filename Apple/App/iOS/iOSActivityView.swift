/// Live transfers and per-account sync status for iPhone and iPad.
struct iOSActivityView: View {
    @Bindable var model: AppModel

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
                        if !data.activeTransfers.isEmpty {
                            Section("In Progress") {
                                ForEach(data.activeTransfers) { item in
                                    HStack(spacing: 12) {
                                        Image(systemName: symbol(for: item.kind))
                                            .foregroundStyle(tint(for: item.kind))
                                            .frame(width: 24)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title).font(.headline)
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

                        if data.totalNeedsALook > 0 {
                            Section("Needs Attention") {
                                Button {
                                    model.selectedTab = .needsALook
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .tinted(.attention)
                                        Text(Wording.needsALook(data.totalNeedsALook))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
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
                                    Image(systemName: rowState.panelSymbol)
                                        .tinted(rowState.tint)
                                        .frame(width: 24)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(summary.accountName).font(.headline)
                                        if let last = summary.lastSync {
                                            Text("Last synced \(RelativeTime.ago(last))")
                                                .font(.caption).secondaryText()
                                        } else {
                                            Text(rowState.title(needsALook: summary.needsALookCount))
                                                .font(.caption).secondaryText()
                                        }
                                        Text(summary.pushConnected ? "Live push connected" : "Periodic sync")
                                            .font(.caption2)
                                            .foregroundStyle(summary.pushConnected ? Color.green : Color.secondary)
                                    }
                                    Spacer()
                                    if summary.pendingCount > 0 {
                                        Text("\(summary.pendingCount)")
                                            .font(.caption.monospacedDigit())
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 2)
                                            .background(.quaternary, in: Capsule())
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .refreshable {
                        model.syncNow()
                        await model.checkSetup()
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

    private func symbol(for kind: ActivityModel.ActiveTransfer.Kind) -> String {
        switch kind {
        case .upload: "arrow.up.circle.fill"
        case .download: "arrow.down.circle.fill"
        case .freeingSpace: "externaldrive.badge.minus"
        case .operation: "arrow.triangle.2.circlepath.circle.fill"
        }
    }

    private func tint(for kind: ActivityModel.ActiveTransfer.Kind) -> Color {
        switch kind {
        case .upload, .download, .operation: .accentColor
        case .freeingSpace: .orange
        }
    }
}

#if DEBUG && canImport(SwiftUI)
#Preview("Activity – typical") { iOSActivityView(model: PreviewData.typical()) }
#Preview("Activity – empty") { iOSActivityView(model: PreviewData.empty()) }
#Preview("Activity – trouble") { iOSActivityView(model: PreviewData.trouble()) }
#endif
