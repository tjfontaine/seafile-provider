import Foundation
import SwiftUI
#if os(iOS)
import UIKit
typealias SharePlatformViewController = UIViewController
#else
import AppKit
typealias SharePlatformViewController = NSViewController
#endif
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: SharePlatformViewController {
    private let stagingDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("seafile-share-\(UUID().uuidString)", isDirectory: true)
    private let model = ShareModel()

    #if os(iOS)
    override func viewDidLoad() {
        super.viewDidLoad()
        let root = ShareSheetView(
            model: model,
            finish: { [weak self] in self?.complete() },
            cancel: { [weak self] in self?.cancelRequest() }
        )
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        beginStaging()
    }
    #else
    override func loadView() {
        let root = ShareSheetView(
            model: model,
            finish: { [weak self] in self?.complete() },
            cancel: { [weak self] in self?.cancelRequest() }
        )
        .frame(minWidth: 380, idealWidth: 420, minHeight: 360, idealHeight: 460)
        let host = NSHostingView(rootView: root)
        host.sizingOptions = [.preferredContentSize]
        view = host
        beginStaging()
    }
    #endif

    private func beginStaging() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
            .map(UncheckedProvider.init)
        let dir = stagingDir
        Task {
            let items = await Self.stage(providers, into: dir)
            model.setStagedItems(items)
            await model.loadAccounts()
        }
    }

    private func complete() {
        try? FileManager.default.removeItem(at: stagingDir)
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func cancelRequest() {
        try? FileManager.default.removeItem(at: stagingDir)
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    private struct UncheckedProvider: @unchecked Sendable {
        let provider: NSItemProvider
    }

    private static func stage(_ providers: [UncheckedProvider], into dir: URL) async -> [StagedShareItem] {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out: [StagedShareItem] = []
        var staging = ShareStaging(directory: dir)

        for (index, wrapped) in providers.enumerated() {
            let p = wrapped.provider
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                let typeID = preferredFileType(p)
                let finalURL = staging.newURL()
                if let suggested = await copyFileRepresentation(wrapped, typeIdentifier: typeID, to: finalURL, index: index) {
                    let finalName = staging.uniqueName(suggested)
                    let size = (try? FileManager.default.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    out.append(StagedShareItem(id: "\(index)-\(finalName)", name: finalName, url: finalURL, size: size))
                    continue
                }
            }
            if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let sharedURL = await loadURL(wrapped) {
                let dest = staging.newURL()
                let content = sharedURL.absoluteString + "\n"
                do { try Data(content.utf8).write(to: dest, options: .withoutOverwriting) }
                catch { continue }
                let name = staging.uniqueName((sharedURL.host ?? "Link") + ".txt")
                let size = Int64(content.utf8.count)
                out.append(StagedShareItem(id: "\(index)-\(name)", name: name, url: dest, size: size))
                continue
            }
            if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               let text = await loadText(wrapped) {
                let dest = staging.newURL()
                do { try Data(text.utf8).write(to: dest, options: .withoutOverwriting) }
                catch { continue }
                let name = staging.uniqueName("Shared Text.txt")
                out.append(StagedShareItem(id: "\(index)-\(name)", name: name, url: dest, size: Int64(text.utf8.count)))
            }
        }
        return out
    }

    private static func preferredFileType(_ p: NSItemProvider) -> String {
        for type in [UTType.fileURL, .movie, .image, .pdf, .item, .data] {
            if p.hasItemConformingToTypeIdentifier(type.identifier) {
                if type == .fileURL { continue }
                return type.identifier
            }
        }
        return p.registeredTypeIdentifiers.first ?? UTType.data.identifier
    }

    private static func copyFileRepresentation(
        _ wrapped: UncheckedProvider,
        typeIdentifier: String,
        to dest: URL,
        index: Int
    ) async -> String? {
        await withCheckedContinuation { continuation in
            wrapped.provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let fallback = "Shared-\(index + 1)" + (url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)")
                let suggested = url.lastPathComponent.isEmpty ? fallback : url.lastPathComponent
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    continuation.resume(returning: suggested)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadURL(_ wrapped: UncheckedProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            wrapped.provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private static func loadText(_ wrapped: UncheckedProvider) async -> String? {
        await withCheckedContinuation { continuation in
            wrapped.provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                continuation.resume(returning: item as? String)
            }
        }
    }
}
