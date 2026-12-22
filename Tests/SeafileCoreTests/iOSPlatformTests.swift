import Foundation
import Testing
@testable import SeafileCore

@Suite("iOS platform wording and notices")
struct iOSPlatformTests {
    @Test("enableInSettings uses Files instructions with no macOS System Settings action on iOS")
    func enableNoticeIOS() {
        let facts = Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: false, extensionReported: false, enabledFor: nil)
        let ios = Setup.notices(facts, startAtLogin: true, loginItem: .requiresApproval, platform: .iOS)
        #expect(ios.count == 1)
        #expect(ios[0].step == .enableInSettings)
        #expect(ios[0].action == nil)
        #expect(ios[0].button == nil)
        #expect(ios[0].message.contains("Files"))
        #expect(!ios[0].message.contains("System Settings"))
        #expect(!ios[0].message.contains("Finder"))
    }

    @Test("enableInSettings and loginItem remain unchanged on macOS")
    func enableAndLoginNoticeMacOS() {
        let facts = Setup.Facts(signedIn: true, domainRegistered: true, userEnabled: false, extensionReported: false, enabledFor: nil)
        let mac = Setup.notices(facts, startAtLogin: true, loginItem: .requiresApproval, platform: .macOS)
        #expect(mac.count == 2)
        #expect(mac[0].step == .enableInSettings)
        #expect(mac[0].action == .openFileProviderSettings)
        #expect(mac[0].button == "Open System Settings")
        #expect(mac[0].message.contains("Finder"))
        #expect(mac[1].step == .loginItem)
        #expect(mac[1].action == .openLoginItemsSettings)
    }

    @Test("onboarding step messages use device/Files wording on iOS")
    func stepMessagesIOS() {
        let keychain = Setup.message(.keychain, detail: "err", platform: .iOS)
        #expect(keychain.contains("this device"))
        #expect(!keychain.contains("this Mac"))

        let addDomain = Setup.message(.addDomain, detail: "not registered", platform: .iOS)
        #expect(addDomain.contains("Files"))
        #expect(!addDomain.contains("Finder"))
        #expect(!addDomain.contains("Applications"))

        let save = Setup.message(.saveAccount, detail: "", platform: .iOS)
        #expect(save.contains("Files"))
        #expect(!save.contains("Finder"))

        let first = Setup.message(.firstListing, detail: "", platform: .iOS)
        #expect(first.contains("Files"))
        #expect(!first.contains("Finder"))
    }

    @Test("HostPlatform helper strings match each platform")
    func hostPlatformHelpers() {
        #expect(HostPlatform.macOS.fileAppName == "Finder")
        #expect(HostPlatform.macOS.devicePhrase == "this Mac")
        #expect(HostPlatform.macOS.osName == "macOS")
        #expect(HostPlatform.iOS.fileAppName == "Files")
        #expect(HostPlatform.iOS.devicePhrase == "this device")
        #expect(HostPlatform.iOS.osName == "iOS")
        #expect(OnboardingText.ready(platform: .iOS) == "Seafile is ready. Your libraries appear in the Files app.")
        #expect(OnboardingText.ready(platform: .macOS) == "Seafile is ready. Your libraries are in Finder's sidebar under Locations.")
        #expect(OnboardingText.deviceName(platform: .iOS) == "Name of this device")
        #expect(OnboardingText.deviceName(platform: .macOS) == "Name of this Mac")
    }

    @Test("UI copy uses native Files/device/iOS wording on iOS and keeps macOS strings unchanged")
    func uiCopyPerPlatform() {
        func assertNoMacTerms(_ s: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(!s.contains("Finder"), "Unexpected Finder in: \(s)", sourceLocation: sourceLocation)
            #expect(!s.contains("this Mac"), "Unexpected this Mac in: \(s)", sourceLocation: sourceLocation)
            #expect(!s.contains("macOS"), "Unexpected macOS in: \(s)", sourceLocation: sourceLocation)
            #expect(!s.contains("System Settings"), "Unexpected System Settings in: \(s)", sourceLocation: sourceLocation)
        }

        // SettingsText
        assertNoMacTerms(SettingsText.allowChanges(platform: .iOS))
        assertNoMacTerms(SettingsText.sharedFooter(platform: .iOS))
        assertNoMacTerms(SettingsText.librariesHeading(platform: .iOS))
        assertNoMacTerms(SettingsText.librariesFooter(platform: .iOS))
        assertNoMacTerms(SettingsText.librariesSignedOut(platform: .iOS))
        assertNoMacTerms(SettingsText.newLibraryMessage(platform: .iOS))
        #expect(SettingsText.librariesHeading(platform: .iOS) == "Show in Files")
        #expect(SettingsText.librariesHeading(platform: .macOS) == "Show in Finder")
        #expect(SettingsText.allowChanges(platform: .macOS) == "Allow changes from this Mac")

        // WebLinks
        assertNoMacTerms(WebLinks.deletedFilesNote(platform: .iOS))
        #expect(WebLinks.deletedFilesNote(platform: .iOS).contains("Restore Deleted Files"))
        #expect(WebLinks.deletedFilesNote(platform: .macOS).contains("Trash on this Mac"))

        // RemoveAccountText
        assertNoMacTerms(RemoveAccountText.title("Work", platform: .iOS))
        assertNoMacTerms(RemoveAccountText.message(pending: 2, notUploaded: 1, platform: .iOS))
        #expect(RemoveAccountText.title("Work", platform: .iOS) == "Remove “Work” from this device?")
        // A missing or stale snapshot cannot rule out local edits.
        for pending: Int? in [nil, 0, 2] {
            let warning = RemoveAccountText.message(pending: pending, platform: .iOS)
            #expect(warning.contains("will be permanently discarded"))
            #expect(!RemoveAccountText.message(pending: pending, platform: .macOS).contains("discarded"))
        }
        #expect(RemoveAccountText.message(pending: nil, notUploaded: 1, platform: .iOS).contains("will be permanently discarded"))
        #expect(RemoveAccountText.title("Work", platform: .macOS) == "Remove “Work” from this Mac?")
        #expect(RemoveAccountText.message(pending: 2, notUploaded: 1, platform: .macOS).contains("Finder on this Mac"))

        // SignInProblem
        assertNoMacTerms(SignInProblem.message(.unreachable, host: "s.local", platform: .iOS))
        assertNoMacTerms(SignInProblem.message(.hostNotFound, host: "s.local", platform: .iOS))
        assertNoMacTerms(SignInProblem.message(.localNetworkDenied, host: "s.local", platform: .iOS))
        #expect(SignInProblem.message(.localNetworkDenied, host: "s.local", platform: .iOS).contains("iOS is blocking"))
        #expect(SignInProblem.message(.localNetworkDenied, host: "s.local", platform: .macOS).contains("System Settings"))

        // ActionSheetText
        assertNoMacTerms(ActionSheetText.cantSyncMessage(platform: .iOS))
        assertNoMacTerms(ActionSheetText.linkFailure(.systemID, platform: .iOS))
        #expect(ActionSheetText.linkFailure(.systemID, platform: .iOS).contains("Files"))
        #expect(ActionSheetText.linkFailure(.systemID, platform: .macOS).contains("Finder"))

        // PermissionText
        assertNoMacTerms(PermissionText.paused(platform: .iOS))
        assertNoMacTerms(PermissionText.pausedFetch(platform: .iOS))
        assertNoMacTerms(PermissionText.lowDiskSpace(platform: .iOS))
        #expect(PermissionText.paused(platform: .iOS).contains("Seafile app"))
        #expect(PermissionText.paused(platform: .macOS).contains("Seafile menu"))
        #expect(PermissionText.lowDiskSpace(platform: .macOS).contains("This Mac"))

        // NeedsALookItem & KeptCopies & AccountSpeech
        #expect(NeedsALookItem.Action.revealInFinder.title(platform: .iOS) == "Show in Files")
        #expect(NeedsALookItem.Action.revealInFinder.title(platform: .macOS) == "Show in Finder")
        let item = NeedsALookItem(id: "1", kind: .uploadFailed, library: "Docs", path: "/a.txt", date: Date())
        assertNoMacTerms(item.confirmation(for: .dontUpload, platform: .iOS)?.message ?? "")
        #expect(item.confirmation(for: .dontUpload, platform: .macOS)?.message.contains("this Mac") == true)
        assertNoMacTerms(KeptCopies.explanation(copyName: "a (copy)", originalName: "a", platform: .iOS))
        #expect(AccountSpeech.openInFinder("Home", platform: .iOS) == "Open Home in Files")
        #expect(AccountSpeech.openInFinder("Home", platform: .macOS) == "Open Home in Finder")
    }
}
