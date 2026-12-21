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
        var usedNames: Set<String> = []

        func uniqueName(_ raw: String) -> String {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = cleaned.isEmpty ? "Shared Item" : cleaned.replacingOccurrences(of: "/", with: "-")
            if !usedNames.contains(base) { usedNames.insert(base); return base }
            let url = URL(fileURLWithPath: base)
            let stem = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension
            var n = 2
            while true {
                let candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                if !usedNames.contains(candidate) { usedNames.insert(candidate); return candidate }
                n += 1
            }
        }

        for (index, wrapped) in providers.enumerated() {
            let p = wrapped.provider
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.image.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) ||
                p.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
                let typeID = preferredFileType(p)
                if let copied = await copyFileRepresentation(wrapped, typeIdentifier: typeID, into: dir, index: index) {
                    let finalName = uniqueName(copied.suggestedName)
                    let finalURL = dir.appendingPathComponent(finalName)
                    if copied.tempURL != finalURL {
                        try? FileManager.default.removeItem(at: finalURL)
                        try? FileManager.default.moveItem(at: copied.tempURL, to: finalURL)
                    }
                    let size = (try? FileManager.default.attributesOfItem(atPath: finalURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    out.append(StagedShareItem(id: "\(index)-\(finalName)", name: finalName, url: finalURL, size: size))
                    continue
                }
            }
            if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let sharedURL = await loadURL(wrapped) {
                let name = uniqueName((sharedURL.host ?? "Link") + ".txt")
                let dest = dir.appendingPathComponent(name)
                let content = sharedURL.absoluteString + "\n"
                try? Data(content.utf8).write(to: dest, options: .atomic)
                let size = Int64(content.utf8.count)
                out.append(StagedShareItem(id: "\(index)-\(name)", name: name, url: dest, size: size))
                continue
            }
            if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
               let text = await loadText(wrapped) {
                let name = uniqueName("Shared Text.txt")
                let dest = dir.appendingPathComponent(name)
                try? Data(text.utf8).write(to: dest, options: .atomic)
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
        into dir: URL,
        index: Int
    ) async -> (tempURL: URL, suggestedName: String)? {
        await withCheckedContinuation { continuation in
            wrapped.provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
                guard let url else {
                    continuation.resume(returning: nil)
                    return
                }
                let fallback = "Shared-\(index + 1)" + (url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)")
                let suggested = url.lastPathComponent.isEmpty ? fallback : url.lastPathComponent
                let dest = dir.appendingPathComponent(".\(UUID().uuidString)-\(index)")
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    continuation.resume(returning: (dest, suggested))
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
