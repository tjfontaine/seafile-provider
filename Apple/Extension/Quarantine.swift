/// Marks fetched content as downloaded (review findings 24, 79): Gatekeeper, Terminal (.command, .terminal,
/// .fileloc) and apps that honour the quarantine (Office for macro documents) then ask before the first
/// open, as they do for a file from the web. Everything is marked, not only files from shared libraries:
/// a library of one's own can hold what someone else uploaded through a share link.
///
/// The value goes on the temp file directly (setxattr). `URLResourceValues.quarantineProperties` needs
/// LaunchServices' events database, which the sandbox cannot open, and failed silently under `try?` on the
/// Mac. The item also carries the attribute (FileProviderItem.extendedAttributes), for the copy the system
/// makes into the domain. VERIFY-ON-MAC (handoff VERIFY 27): `xattr -p com.apple.quarantine` on a fetched
/// file, and the "downloaded from the internet" prompt on a fetched .command.
enum Quarantine {
    static let log = Logger(subsystem: AppGroup.bundlePrefix, category: "quarantine")

    static func mark(_ url: URL, item: ProviderItem) {
        let value = QuarantineAttribute.value(itemID: item.id, mtime: item.mtime)
        let err = XAttr.set(url.path, name: QuarantineAttribute.name, value: Data(value.utf8))
        if err != 0 { log.error("quarantine not set: errno \(err, privacy: .public)") }
    }
}
