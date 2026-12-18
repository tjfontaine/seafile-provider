/// Marks fetched content as downloaded (review finding 24): Gatekeeper, Terminal (.command, .terminal,
/// .fileloc) and apps that honour the quarantine (Office for macro documents) then ask before the first
/// open, as they do for a file from the web. Everything is marked, not only files from shared libraries:
/// a library of one's own can hold what someone else uploaded through a share link.
/// VERIFY-ON-MAC (test plan step 14): the attribute survives the system's copy into the domain, and
/// opening a fetched .command shows the "downloaded from the internet" prompt.
enum Quarantine {
    static func mark(_ url: URL) {
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Seafile",
                                       kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        var u = url
        try? u.setResourceValues(values)
    }
}
