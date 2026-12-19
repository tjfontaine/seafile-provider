import Foundation
import Testing
@testable import SeafileCore

/// Finding 270: a production server on the LAN failed the server check as "unreachable" with no word
/// about macOS Local Network privacy.
@Suite struct LocalNetworkTests {
    @Test func f270_privateAddresses() {
        // synthetic addresses, written as octets (the public tree carries no private address literals)
        func v4(_ o: [Int]) -> String { o.map(String.init).joined(separator: ".") }
        let lan = [v4([10, 1, 2, 3]), v4([172, 16, 0, 1]), v4([172, 31, 255, 255]), v4([192, 168, 1, 10]), "169.254.3.4", "fd12::1", "fe80::1"]
        for a in lan {
            #expect(LocalNetwork.isPrivate(a), "\(a)")
        }
        for a in ["8.8.8.8", "172.32.0.1", "100.64.0.1", "127.0.0.1", "2001:db8::1", "::1", "files.example.org"] {
            #expect(!LocalNetwork.isPrivate(a), "\(a)")
        }
        #expect(LocalNetwork.mayBeLocal(v4([10, 0, 0, 5])) && LocalNetwork.mayBeLocal("[fd00::5]"))
        #expect(!LocalNetwork.mayBeLocal("127.0.0.1"))
    }

    @Test func f270_unreachableOnTheLANNamesTheSetting() {
        let down = SeafileError.unreachable(["files.example.org"])
        let m = SignInProblem.message(down, host: "files.example.org", mayBeLocal: true)
        #expect(m.hasPrefix("Seafile couldn't connect to “files.example.org”.") && m.hasSuffix("Privacy & Security › Local Network, then try again."))
        #expect(SignInProblem.message(down, host: "files.example.org", mayBeLocal: false) == SignInProblem.message(down, host: "files.example.org"))
        // other causes keep their own sentence
        #expect(!SignInProblem.message(SeafileError.unauthorized, host: "h", mayBeLocal: true).contains("Local Network"))
    }

    /// The app declares why it uses the local network; the extension shares the app's permission and has
    /// no key of its own (TN3179: "add … to the app's Info.plist, not to the app extension's").
    @Test func f270_appDeclaresLocalNetworkUse() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("Apple/App/Info.plist"), encoding: .utf8)
        let ext = try String(contentsOf: root.appendingPathComponent("Apple/Extension/Info.plist"), encoding: .utf8)
        #expect(app.contains("<key>NSLocalNetworkUsageDescription</key><string>Seafile connects to your Seafile server on your local network.</string>"))
        #expect(!ext.contains("NSLocalNetworkUsageDescription"))
    }
}
