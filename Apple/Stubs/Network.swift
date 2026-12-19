import Foundation

private func stub(_ f: String = #function) -> Never { fatalError("AppleStubs: \(f) is a Linux type-check stub") }

// MARK: Network (declarations in APPLE-DECLARATIONS.md: NWConnection, NWEndpoint, NWPath, NWParameters)

public final class NWParameters: @unchecked Sendable {
    public class var tcp: NWParameters { stub() }
}

public struct NWError: Error, Equatable, Sendable {}

public enum NWEndpoint: Sendable {
    case url(URL)
}

public struct NWPath: Sendable {
    public enum UnsatisfiedReason: Equatable, Hashable, Sendable { case notAvailable, cellularDenied, wifiDenied, localNetworkDenied, vpnInactive }
    public var unsatisfiedReason: NWPath.UnsatisfiedReason { stub() }
}

public final class NWConnection: @unchecked Sendable {
    public enum State: Equatable, Sendable { case setup, waiting(NWError), preparing, ready, failed(NWError), cancelled }
    public init(to: NWEndpoint, using: NWParameters) { stub() }
    public final var stateUpdateHandler: (@Sendable (NWConnection.State) -> Void)? { get { stub() } set { stub() } }
    public final var currentPath: NWPath? { stub() }
    public final func start(queue: DispatchQueue) { stub() }
    public final func cancel() { stub() }
}
