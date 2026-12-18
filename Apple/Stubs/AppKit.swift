import Foundation

private func stub(_ f: String = #function) -> Never { fatalError("AppleStubs: \(f) is a Linux type-check stub") }

public typealias NSRect = CGRect

@MainActor open class NSResponder: NSObject {}

@MainActor open class NSView: NSResponder {
    open var frame: NSRect { get { stub() } set { stub() } }
}

@MainActor open class NSViewController: NSResponder {
    open var view: NSView { get { stub() } set { stub() } }
    open func loadView() { stub() }
}

@MainActor open class NSWindow: NSResponder {
    public override init() { stub() }
}

@MainActor public protocol NSApplicationDelegate: NSObjectProtocol {
    func applicationDidFinishLaunching(_ notification: Notification)
}

@MainActor open class NSApplication: NSResponder {
    public static var shared: NSApplication { stub() }
    nonisolated public static let didBecomeActiveNotification = Notification.Name("NSApplicationDidBecomeActiveNotification")
    open var keyWindow: NSWindow? { stub() }
    open var servicesProvider: AnyObject? { get { stub() } set { stub() } }
    open func terminate(_ sender: Any?) { stub() }
    public struct ModalResponse: Equatable, Sendable {
        public let rawValue: Int
        public static let OK = ModalResponse(rawValue: 1)
        public static let cancel = ModalResponse(rawValue: 0)
    }
}

@MainActor public func NSUpdateDynamicServices() { stub() }

@MainActor open class NSSavePanel: NSWindow {
    open var prompt: String { get { stub() } set { stub() } }
    open var message: String { get { stub() } set { stub() } }
    open var url: URL? { stub() }
    open func runModal() -> NSApplication.ModalResponse { stub() }
}

@MainActor open class NSOpenPanel: NSSavePanel {
    public override init() { stub() }
    open var canChooseDirectories: Bool { get { stub() } set { stub() } }
    open var canChooseFiles: Bool { get { stub() } set { stub() } }
    open var allowsMultipleSelection: Bool { get { stub() } set { stub() } }
}

open class NSWorkspace: NSObject, @unchecked Sendable {
    public static var shared: NSWorkspace { stub() }
    open var notificationCenter: NotificationCenter { stub() }
    public static let willSleepNotification = Notification.Name("NSWorkspaceWillSleepNotification")
    public static let didWakeNotification = Notification.Name("NSWorkspaceDidWakeNotification")
    @discardableResult open func open(_ url: URL) -> Bool { stub() }
    open func activateFileViewerSelecting(_ fileURLs: [URL]) { stub() }
}

open class NSPasteboard: NSObject, @unchecked Sendable {
    public struct PasteboardType: RawRepresentable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let string = PasteboardType(rawValue: "public.utf8-plain-text")
    }
    public struct ReadingOptionKey: RawRepresentable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let urlReadingFileURLsOnly = ReadingOptionKey(rawValue: "NSPasteboardURLReadingFileURLsOnlyKey")
    }
    public static var general: NSPasteboard { stub() }
    @discardableResult open func clearContents() -> Int { stub() }
    @discardableResult open func setString(_ string: String, forType dataType: PasteboardType) -> Bool { stub() }
}

// MARK: AuthenticationServices

public typealias ASPresentationAnchor = NSWindow

@MainActor public protocol ASWebAuthenticationPresentationContextProviding: NSObjectProtocol {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor
}

// not Sendable (Apple docs)
open class ASWebAuthenticationSession: NSObject {
    open class Callback: NSObject, @unchecked Sendable {
        open class func customScheme(_ customScheme: String) -> Self { stub() }
        open class func https(host: String, path: String) -> Self { stub() }
        open func matchesURL(_ url: URL) -> Bool { stub() }
    }
    public typealias CompletionHandler = (URL?, (any Error)?) -> Void
    public init(url URL: URL, callback: Callback, completionHandler: @escaping CompletionHandler) { stub() }
    open var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)? { get { stub() } set { stub() } }
    open var prefersEphemeralWebBrowserSession: Bool { get { stub() } set { stub() } }
    open var canStart: Bool { stub() }
    open func start() -> Bool { stub() }
    open func cancel() { stub() }
}

// MARK: FileProviderUI

open class FPUIActionExtensionContext: NSObject, @unchecked Sendable {
    open var domainIdentifier: NSFileProviderDomainIdentifier? { stub() }
    open func completeRequest() { stub() }
    open func cancelRequest(withError error: any Error) { stub() }
}

@MainActor open class FPUIActionExtensionViewController: NSViewController {
    open var extensionContext: FPUIActionExtensionContext { stub() }
    open func prepare(forAction actionIdentifier: String, itemIdentifiers: [NSFileProviderItemIdentifier]) {}
    open func prepare(forError error: any Error) {}
}

// MARK: ServiceManagement

// not Sendable in the declarations reference; used from the main actor only
open class SMAppService: NSObject {
    public enum Status: Int, Sendable { case notRegistered = 0, enabled = 1, requiresApproval = 2, notFound = 3 }
    open class var mainApp: SMAppService { stub() }
    open var status: SMAppService.Status { stub() }
    open func register() throws { stub() }
    open func unregister() throws { stub() }
    open class func openSystemSettingsLoginItems() { stub() }
}
