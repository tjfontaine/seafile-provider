/// Finder integration: "Services > Import into Seafile" on folders, and "Open in Seafile (browser)" for
/// items inside a Seafile location (declared under NSServices in the app's Info.plist).
///
/// The handlers are Objective-C selectors, so they exist only where Objective-C does (the Mac). On Linux the
/// type-check covers everything else in the app.
@MainActor
final class ServicesProvider: NSObject {
    let model: AppModel
    init(model: AppModel) { self.model = model }

    func handleImport(_ urls: [URL]) {
        guard let folder = urls.first(where: { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) else { return }
        model.beginImport(folder: folder)
    }

    #if canImport(ObjectiveC)
    /// VERIFY-ON-MAC: selector shape for NSServices handlers (`NSMessage` = importIntoSeafile).
    @objc func importIntoSeafile(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        handleImport(urls)
    }
    #endif
}
