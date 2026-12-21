import Foundation
import Testing
@testable import SeafileCore

@Suite("AccountStorageInfo")
struct AccountStorageTests {
    @Test func limitedQuotaNormal() {
        let info = SeafileClient.AccountStorageInfo(usage: 25_000_000_000, total: 100_000_000_000)
        #expect(info.total == 100_000_000_000)
        #expect(info.available == 75_000_000_000)
        #expect(info.fractionUsed == 0.25)
        #expect(!info.isNearFull)
        #expect(!info.isCritical)
        #expect(info.summaryLine.contains(" of "))
        #expect(info.summaryLine.hasSuffix(" used"))
    }

    @Test func nearFullAndCriticalThresholds() {
        let near = SeafileClient.AccountStorageInfo(usage: 86, total: 100)
        #expect(near.isNearFull)
        #expect(!near.isCritical)

        let critical = SeafileClient.AccountStorageInfo(usage: 95, total: 100)
        #expect(critical.isNearFull)
        #expect(critical.isCritical)
    }

    @Test func overQuotaClampsAvailableAndFraction() {
        let over = SeafileClient.AccountStorageInfo(usage: 120, total: 100)
        #expect(over.available == 0)
        #expect(over.fractionUsed == 1.0)
        #expect(over.isNearFull)
        #expect(over.isCritical)
    }

    @Test func unlimitedQuotaWhenNegativeOrNil() {
        let neg = SeafileClient.AccountStorageInfo(usage: 500_000, total: -2)
        #expect(neg.total == nil)
        #expect(neg.available == nil)
        #expect(neg.fractionUsed == nil)
        #expect(!neg.isNearFull)
        #expect(!neg.isCritical)
        #expect(neg.summaryLine.hasSuffix("used on server"))

        let nilTotal = SeafileClient.AccountStorageInfo(usage: -10, total: nil)
        #expect(nilTotal.usage == 0)
        #expect(nilTotal.total == nil)
        #expect(nilTotal.available == nil)
        #expect(nilTotal.fractionUsed == nil)
    }
}
