import Foundation
import Testing
@testable import LogicProMCP

struct LogicVersionTests {
    @Test(arguments: [
        ("13.0", true), ("13.0.1", true), ("13.1", true), ("14.0", true),
        ("12.3.1", false), ("unknown", false), ("13.x", false), ("13..1", false), ("", false),
    ])
    func behavior(_ version: String, _ expected: Bool) {
        let usesLogic13 = LogicProSupport.usesLogic13Behavior(version)
        let supportsOSC = OSCChannel.supportsLogicVersion(version)
        let permitsEventList = QualifiedProviderRegistry(receipt: nil).permitsEventList(
            version: version, build: "7801.111.1", locale: "en-US")
        let permitsEdit = OfflineVersionGate.check(fileFormat: 2514, installed: version, checkInstalled: true).allowed
        if expected {
            #expect(usesLogic13)
        } else {
            #expect(!usesLogic13)
        }
        // Build 7801.111.1 is the measured 13.0.1; the same build number with another version is no host we ran.
        #expect(version == "13.0.1" ? permitsEventList : !permitsEventList)
        if ["13.0", "13.0.1", "13.1"].contains(version) {
            #expect(supportsOSC)
            #expect(permitsEdit)
        } else {
            #expect(!supportsOSC)
            #expect(!permitsEdit)
        }
        #expect(!OfflineVersionGate.check(fileFormat: 2600, installed: version, checkInstalled: true).allowed)
    }

    @Test func eventListNeedsBothCompleteDesktopRuns() {
        typealias Receipt = QualifiedProviderRegistry.Receipt
        let run = Receipt.Run(measuredAt: "2024-01-01T00:00:00Z", proofs: Receipt.required)
        func permits(_ runs: [String: Receipt.Run], build: String = "7900") -> Bool {
            let receipt = Receipt(version: "13.1", build: "7900", measurement: "desktop-event-list", runs: runs)
            return QualifiedProviderRegistry(receipt: receipt).permitsEventList(
                version: "13.1", build: build, locale: "en-US")
        }
        let both = ["en-US": run, "ko-KR": run]
        #expect(permits(both))
        #expect(!permits(both, build: "7901"))
        #expect(!permits(["en-US": run]))
        let partial = Receipt.Run(measuredAt: run.measuredAt, proofs: run.proofs.subtracting(["candidate-authored-match"]))
        #expect(!permits(["en-US": run, "ko-KR": partial]))
    }

    @Test func receiptRequiresAnIntactAppendOnThisHost() {
        #expect(!LogicProSupport.usesLogic13Behavior(nil))
        typealias Slot = AccessibilityChannel.TrailingRowReceipt.Slot
        let first = Slot(name: "Compressor", x: 0, y: 0, width: 80, height: 16, bypassValue: false)
        let last = Slot(name: "ChromaVerb", x: 0, y: 16, width: 80, height: 16, bypassValue: false)
        func covers(_ after: [Slot], build: String = "7801.111.1", version: String = "13.0.1") -> Bool {
            let receipt = AccessibilityChannel.TrailingRowReceipt(
                version: "13.0.1", build: "7801.111.1", measurement: "trailing-row-append",
                measuredAt: "2026-12-27T12:00:00Z", before: [first], after: after)
            return receipt.covers(version: version, build: build, now: Date(timeIntervalSince1970: 1_900_000_000))
        }
        let appended = [first, last]
        #expect(covers(appended))
        #expect(!covers([last]))
        // 13.0.1, 2026-12-28: a strip of three rows grew by one, and all of them stood 21 points higher.
        let grown = [Slot(name: "Compressor", x: 0, y: -21, width: 80, height: 16, bypassValue: false),
                     Slot(name: "ChromaVerb", x: 0, y: -5, width: 80, height: 16, bypassValue: false)]
        #expect(covers(grown))
        #expect(!covers([grown[0], last, last]))
        let changed = Slot(name: "Compressor", x: 0, y: 0, width: 80, height: 16, bypassValue: true)
        #expect(!covers([changed, last]))
        #expect(!covers(appended, build: "7900"))
        #expect(!covers(appended, version: "13.1"))
    }
}
