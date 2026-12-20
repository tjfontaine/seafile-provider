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
    open var identifier: NSUserInterfaceItemIdentifier? { get { stub() } set { stub() } }
    open var title: String { get { stub() } set { stub() } }
    open var isVisible: Bool { stub() }
    open var isKeyWindow: Bool { stub() }
    open var occlusionState: NSWindow.OcclusionState { stub() }
    open func makeKey() { stub() }
    open func makeKeyAndOrderFront(_ sender: Any?) { stub() }
    nonisolated public static let willCloseNotification = Notification.Name("NSWindowWillCloseNotification")
    public struct OcclusionState: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let visible = Self(rawValue: 1 << 1)
    }
}

public struct NSUserInterfaceItemIdentifier: RawRepresentable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
}

@MainActor open class NSEvent: NSObject {
    open var keyCode: UInt16 { stub() }
    open var window: NSWindow? { stub() }
    public struct EventTypeMask: OptionSet, Sendable {
        public let rawValue: UInt64
        public init(rawValue: UInt64) { self.rawValue = rawValue }
        public static let keyDown = Self(rawValue: 1 << 10)
    }
    open class func addLocalMonitorForEvents(matching mask: NSEvent.EventTypeMask, handler block: @escaping (NSEvent) -> NSEvent?) -> Any? { stub() }
    open class func removeMonitor(_ eventMonitor: Any) { stub() }
}

@MainActor public protocol NSApplicationDelegate: NSObjectProtocol {
    func applicationDidFinishLaunching(_ notification: Notification)
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool
    func application(_ application: NSApplication, open urls: [URL])
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply
}
// optional in Objective-C
extension NSApplicationDelegate {
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { true }
    public func application(_ application: NSApplication, open urls: [URL]) {}
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateNow }
}

public typealias NSSize = CGSize

// not Sendable (Apple docs)
open class NSImage: NSObject {
    public convenience init?(systemSymbolName name: String, accessibilityDescription description: String?) { stub() }
    public convenience init(size: NSSize, flipped drawingHandlerShouldBeCalledWithFlippedContext: Bool, drawingHandler: @escaping (NSRect) -> Bool) { stub() }
    open var isTemplate: Bool { get { stub() } set { stub() } }
    open var size: NSSize { get { stub() } set { stub() } }
    open func withSymbolConfiguration(_ configuration: SymbolConfiguration) -> NSImage? { stub() }
    open func draw(in rect: NSRect) { stub() }
    open class SymbolConfiguration: NSObject, @unchecked Sendable {
        public convenience init(pointSize: CGFloat, weight: NSFont.Weight) { stub() }
    }
}
open class NSFont: NSObject, @unchecked Sendable {
    public struct Weight: Hashable, Sendable {
        public let rawValue: CGFloat
        public init(rawValue: CGFloat) { self.rawValue = rawValue }
        public static let regular = Weight(rawValue: 0), medium = Weight(rawValue: 0.23), semibold = Weight(rawValue: 0.3)
    }
}
public enum NSCompositingOperation: UInt, Sendable { case clear = 0, copy = 1, sourceOver = 2 }
open class NSGraphicsContext: NSObject {
    open class var current: NSGraphicsContext? { get { stub() } set { stub() } }
    open var compositingOperation: NSCompositingOperation { get { stub() } set { stub() } }
}
open class NSBezierPath: NSObject {
    public init(ovalIn rect: NSRect) { stub() }
    open func fill() { stub() }
}

@MainActor open class NSApplication: NSResponder {
    public static var shared: NSApplication { stub() }
    nonisolated public static let didBecomeActiveNotification = Notification.Name("NSApplicationDidBecomeActiveNotification")
    open func hide(_ sender: Any?) { stub() }
    open var keyWindow: NSWindow? { stub() }
    open var isActive: Bool { stub() }
    open var windows: [NSWindow] { stub() }
    open var servicesProvider: AnyObject? { get { stub() } set { stub() } }
    open func terminate(_ sender: Any?) { stub() }
    public enum TerminateReply: UInt, Sendable { case terminateCancel = 0, terminateNow = 1, terminateLater = 2 }
    open func reply(toApplicationShouldTerminate shouldTerminate: Bool) { stub() }
    public struct ActivationOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let activateAllWindows = ActivationOptions(rawValue: 1 << 0)
    }
    open func activate() { stub() }
    public enum ActivationPolicy: Int, Sendable { case regular = 0, accessory = 1, prohibited = 2 }
    open func activationPolicy() -> NSApplication.ActivationPolicy { stub() }
    open func setActivationPolicy(_ activationPolicy: NSApplication.ActivationPolicy) -> Bool { stub() }
    public struct ModalResponse: Equatable, Sendable {
        public let rawValue: Int
        public static let OK = ModalResponse(rawValue: 1)
        public static let cancel = ModalResponse(rawValue: 0)
    }
}

@MainActor public func NSUpdateDynamicServices() { stub() }

@MainActor open class NSSavePanel: NSWindow {
    public override init() { stub() }
    open var nameFieldStringValue: String { get { stub() } set { stub() } }
    open var prompt: String { get { stub() } set { stub() } }
    open var message: String { get { stub() } set { stub() } }
    open var url: URL? { stub() }
    open func runModal() -> NSApplication.ModalResponse { stub() }
}

@MainActor open class NSOpenPanel: NSSavePanel {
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
    open var frontmostApplication: NSRunningApplication? { stub() }
    open func activateFileViewerSelecting(_ fileURLs: [URL]) { stub() }
    open class OpenConfiguration: NSObject, @unchecked Sendable {
        public override init() { stub() }
        open var createsNewApplicationInstance: Bool { get { stub() } set { stub() } }
    }
    open func openApplication(at applicationURL: URL, configuration: NSWorkspace.OpenConfiguration,
                              completionHandler: (@Sendable (NSRunningApplication?, (any Error)?) -> Void)? = nil) { stub() }
}

open class NSRunningApplication: NSObject, @unchecked Sendable {
    open var bundleIdentifier: String? { stub() }
    open var processIdentifier: pid_t { stub() }
    open class var current: NSRunningApplication { stub() }
    open class func runningApplications(withBundleIdentifier bundleIdentifier: String) -> [NSRunningApplication] { stub() }
    @discardableResult open func activate(options: NSApplication.ActivationOptions = []) -> Bool { stub() }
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
    open class func agent(plistName: String) -> Self { stub() }
    open var status: SMAppService.Status { stub() }
    open func register() throws { stub() }
    open func unregister() throws { stub() }
    open class func openSystemSettingsLoginItems() { stub() }
}

extension RunLoop.Mode {
    public static let modalPanel = RunLoop.Mode("NSModalPanelRunLoopMode")
}


// Foundation on macOS (not in swift-corelibs-foundation)
open class DistributedNotificationCenter: NotificationCenter, @unchecked Sendable {
    open class func `default`() -> DistributedNotificationCenter { stub() }
    open func postNotificationName(_ name: NSNotification.Name, object: String?, userInfo: [AnyHashable: Any]? = nil, deliverImmediately: Bool) { stub() }
}
