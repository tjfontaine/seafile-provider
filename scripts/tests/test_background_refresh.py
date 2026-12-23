"""Exercise the iOS registration on a host without launching the app or a server."""
from pathlib import Path
import subprocess
import tempfile
import unittest

APP = Path(__file__).resolve().parents[2] / 'Apple/App/iOS/SeafileProvideriOSApp.swift'

# Model the Objective-C callback boundary: nil selects a private queue, and
# expiration may arrive on a different queue from the launch callback.
HARNESS = '''
import Foundation
let mode = CommandLine.arguments[1]
@MainActor enum State {
    static var scheduled = 0
    static var loads = 0
    static var signals: [Int] = []
    static var expire: (() -> Void)?
}
class BGTask {
    @MainActor func setTaskCompleted(success: Bool) {
        let expected: [Int]
        switch mode {
        case "normal", "partial": expected = [1, 2, 3]
        case "midway": expected = [1]
        default: expected = []
        }
        guard State.scheduled == (mode == "wrong" ? 0 : 1),
              State.loads == (["wrong", "expire"].contains(mode) ? 0 : 1),
              State.signals == expected else { exit(2) }
        exit(success == ["normal", "empty", "missing"].contains(mode) ? 0 : 1)
    }
}
final class BGAppRefreshTask: BGTask {
    @MainActor var expirationHandler: (() -> Void)? {
        didSet { State.expire = expirationHandler }
    }
}
struct BGTaskScheduler: Sendable {
    static let shared = BGTaskScheduler()
    func register(forTaskWithIdentifier: String, using queue: DispatchQueue?,
                  handler: @escaping (BGTask) -> Void) {
        nonisolated(unsafe) let launch = handler
        (queue ?? DispatchQueue(label: "refresh")).async {
            launch(mode == "wrong" ? BGTask() : BGAppRefreshTask())
            if mode == "expire" { MainActor.assumeIsolated {
                nonisolated(unsafe) let cancel = State.expire!
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { cancel(); done.signal() }
                done.wait()
            } }
        }
    }
}
enum AppGroup {
    static let accounts = AppGroupStore()
    struct AppGroupStore {
        @MainActor func loadIfPresent() throws -> [Int]? {
            State.loads += 1
            switch mode {
            case "missing": return nil
            case "empty": return []
            case "unreadable": throw CocoaError(.fileReadCorruptFile)
            default: return [1, 2, 3]
            }
        }
    }
}
@MainActor enum DomainController {
    @discardableResult static func signal(_ account: Int) async -> Bool {
        State.signals.append(account)
        if mode == "midway" && account == 1 { State.expire?() }
        return mode != "partial" || account != 2
    }
}
@MainActor struct Probe {
    static let refreshTaskID = "test"
    static func scheduleBackgroundRefresh() { State.scheduled += 1 }
    static func start() { registerBackgroundRefresh() }
'''


class BackgroundRefreshTests(unittest.TestCase):
    def test_launch_and_expiration(self):
        source = APP.read_text()
        registration = source[source.index('    private static func registerBackgroundRefresh()'):
                              source.index('    static func scheduleBackgroundRefresh()')]
        with tempfile.TemporaryDirectory() as tmp:
            main = Path(tmp) / 'main.swift'
            exe = Path(tmp) / 'probe'
            main.write_text(HARNESS + registration + '}\nProbe.start()\ndispatchMain()\n')
            subprocess.run(['swiftc', '-swift-version', '6', '-enable-actor-data-race-checks',
                            str(main), '-o', str(exe)], check=True)
            for mode in ('normal', 'expire', 'midway', 'wrong', 'empty', 'missing', 'unreadable', 'partial'):
                with self.subTest(mode=mode):
                    result = subprocess.run([str(exe), mode], cwd=tmp, capture_output=True, timeout=10)
                    self.assertEqual(result.returncode, 0, result.stderr.decode(errors='replace')[:900])
