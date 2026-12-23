#if os(macOS)
import Foundation
import Security
import Testing
@testable import SeafileCore

/// A private, one-run loopback trust anchor. No Keychain changes, no HTTP redirects.
private final class RotationTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let certificate: Data
    let port: Int
    init(_ certificate: Data, port: Int) { self.certificate = certificate; self.port = port }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", space.port == port,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let anchor = SecCertificateCreateWithData(nil, certificate as CFData),
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              SecCertificateCopyData(leaf) as Data == certificate else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@Suite(.enabled(if: Scratch.enabled && Scratch.env["SEAFILE_ROTATION_CERT"] != nil))
struct AppleRotationTests {
    @Test func importAndResync() async throws {
        let port = try #require(Int(Scratch.env["SEAFILE_ROTATION_PORT"] ?? ""))
        let url = try #require(URL(string: "https://127.0.0.1:\(port)"))
        let cert = try Data(contentsOf: URL(fileURLWithPath: try #require(Scratch.env["SEAFILE_ROTATION_CERT"])))
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil; cfg.httpCookieStorage = nil; cfg.urlCredentialStorage = nil
        let session = URLSession(configuration: cfg, delegate: RotationTrust(cert, port: port), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let t = URLSessionTransport(session: session)
        let c = SeafileClient(endpoints: EndpointSelector(candidates: [url], transport: t), transport: t)
        try await Scratch.signIn(c)
        let info = try await c.serverInfo()
        try #require(info.supportsUploadSessions && info.supportsFileSHA256)
        let repo = try await c.createLibrary(name: "rotation-\(UUID().uuidString)")
        let engine = try await SyncEngine(client: c, store: try StateStore(path: nil), deviceName: "Loopback")
        _ = try await engine.refreshLibraries()
        _ = try await engine.sync(repo)
        let count = Scratch.env["SEAFILE_ROTATION_LARGE"] == "1" ? 4096 : 1024
        let reader = BlockReader(client: c, repo: repo)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for lane in 0..<6 {
                group.addTask {
                    for i in stride(from: lane, to: count, by: 6) {
                        let name = "item-\(i).bin"
                        let data = Data(repeating: UInt8(truncatingIfNeeded: i), count: (i % 16 == 0 ? 4194304 : 65536) + i + 1)
                        var options = UploadOptions(); options.chunkSize = 1 << 20
                        options.session = SessionResume(sessionID: nil) { _ in }
                        let file = try await c.upload(repo, parentDir: "/", name: name, source: DataSource(data),
                                                      precondition: .mustNotExist, options: options)
                        guard file.name == name, !file.keptBoth else { throw SeafileError.corrupt("unexpected rename") }
                        let layout = try await reader.layout(file: file.fileID)
                        let bytes = try await reader.read(layout, range: 0..<layout.size)
                        guard bytes == data else { throw SeafileError.corrupt("readback mismatch") }
                    }
                }
            }
            try await group.waitForAll()
        }
        _ = try await engine.sync(repo)
        let first = try await engine.children(of: .library(repo))
        try #require(first.count == count)
        try #require(Set(first.map(\.filename)) == Set((0..<count).map { "item-\($0).bin" }))
        _ = try await engine.sync(repo)
        let second = try await engine.children(of: .library(repo))
        #expect(second.count == count)
        #expect(Set(second.map(\.filename)) == Set(first.map(\.filename)))
    }
}
#endif
