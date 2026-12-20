import Foundation

private func stub(_ f: String = #function) -> Never { fatalError("AppleStubs: \(f) is a Linux type-check stub") }

// UserNotifications, as declared in APPLE-DECLARATIONS.md (not Sendable unless listed there).

public struct UNAuthorizationOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let badge = Self(rawValue: 1 << 0), sound = Self(rawValue: 1 << 1), alert = Self(rawValue: 1 << 2)
}

public struct UNNotificationPresentationOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let badge = Self(rawValue: 1 << 0), sound = Self(rawValue: 1 << 1), list = Self(rawValue: 1 << 3), banner = Self(rawValue: 1 << 4)
}

public let UNNotificationDefaultActionIdentifier = "com.apple.UNNotificationDefaultActionIdentifier"

open class UNNotificationContent: NSObject {
    open var title: String { stub() }
    open var body: String { stub() }
    open var userInfo: [AnyHashable: Any] { stub() }
    open var categoryIdentifier: String { stub() }
    open var threadIdentifier: String { stub() }
}

open class UNMutableNotificationContent: UNNotificationContent {
    public override init() { stub() }
    open override var title: String { get { stub() } set { stub() } }
    open override var body: String { get { stub() } set { stub() } }
    open override var userInfo: [AnyHashable: Any] { get { stub() } set { stub() } }
    open override var categoryIdentifier: String { get { stub() } set { stub() } }
    open override var threadIdentifier: String { get { stub() } set { stub() } }
}

open class UNNotificationTrigger: NSObject {}

open class UNNotificationRequest: NSObject {
    public convenience init(identifier: String, content: UNNotificationContent, trigger: UNNotificationTrigger?) { stub() }
    open var identifier: String { stub() }
    open var content: UNNotificationContent { stub() }
}

open class UNNotification: NSObject {
    open var request: UNNotificationRequest { stub() }
}

open class UNNotificationResponse: NSObject {
    open var actionIdentifier: String { stub() }
    open var notification: UNNotification { stub() }
}

public struct UNNotificationActionOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let foreground = Self(rawValue: 1 << 2)
}
public struct UNNotificationCategoryOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
}

open class UNNotificationAction: NSObject {
    public convenience init(identifier: String, title: String, options: UNNotificationActionOptions = []) { stub() }
}

open class UNNotificationCategory: NSObject {
    public convenience init(identifier: String, actions: [UNNotificationAction], intentIdentifiers: [String], options: UNNotificationCategoryOptions = []) { stub() }
}

public protocol UNUserNotificationCenterDelegate: NSObjectProtocol {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping @Sendable () -> Void)
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void)
}
// optional in Objective-C
extension UNUserNotificationCenterDelegate {
    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {}
    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {}
}

open class UNUserNotificationCenter: NSObject {
    open class func current() -> UNUserNotificationCenter { stub() }
    open weak var delegate: (any UNUserNotificationCenterDelegate)? { get { stub() } set { stub() } }
    open func requestAuthorization(options: UNAuthorizationOptions = []) async throws -> Bool { stub() }
    open func add(_ request: UNNotificationRequest) async throws { stub() }
    open func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable ((any Error)?) -> Void)? = nil) { stub() }
    open func requestAuthorization(options: UNAuthorizationOptions = [], completionHandler: @escaping @Sendable (Bool, (any Error)?) -> Void) { stub() }
    open func setNotificationCategories(_ categories: Set<UNNotificationCategory>) { stub() }
    open func removeDeliveredNotifications(withIdentifiers identifiers: [String]) { stub() }
    open func getNotificationSettings(completionHandler: @escaping @Sendable (UNNotificationSettings) -> Void) { stub() }
}

// not Sendable in the SDK headers; read inside the completion handler only
open class UNNotificationSettings: NSObject, @unchecked Sendable {
    open var authorizationStatus: UNAuthorizationStatus { stub() }
}

public enum UNAuthorizationStatus: Int, Sendable { case notDetermined = 0, denied = 1, authorized = 2, provisional = 3, ephemeral = 4 }
