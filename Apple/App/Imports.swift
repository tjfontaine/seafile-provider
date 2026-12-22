#if os(Linux)
@_exported import AppleStubs
#if canImport(FoundationNetworking)
@_exported import FoundationNetworking
#endif
#else
#if os(macOS)
@_exported import AppKit
@_exported import ServiceManagement
#elseif os(iOS)
@_exported import UIKit
@_exported import BackgroundTasks
@_exported import ActivityKit
@_exported import WidgetKit
#endif
@_exported import SwiftUI
@_exported import FileProvider
@_exported import AuthenticationServices
@_exported import UserNotifications
@_exported import UniformTypeIdentifiers
@_exported import os
#endif
@_exported import Foundation
@_exported import Observation
@_exported import SeafileCore
@_exported import ProviderShared
