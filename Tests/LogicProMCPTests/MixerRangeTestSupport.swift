@preconcurrency import ApplicationServices
import Foundation
@testable import LogicProMCP

/// Scripts for the batched read (`AXUIElementCopyMultipleAttributeValues`) the mixer verifier uses
/// for each final sample: the slider's value, minimum and maximum in ONE message.
enum MixerRangeTestSupport {
    /// What one batched read of a slider's value, minimum and maximum answers.
    enum BatchAnswer {
        case snapshot(raw: Double, min: Double, max: Double)
        case failure
        case twoValuesOnly(raw: Double, min: Double)
        /// A valid value and minimum with a maximum that did not read (an AX error entry).
        case missingMaximum(raw: Double, min: Double)
    }

    /// A clock that only moves when the code under test sleeps, so waits cost no wall time.
    final class VirtualClock: @unchecked Sendable {
        var now: Double = 0
        var sleeps: [UInt32] = []
        func sleep(_ micros: UInt32) { sleeps.append(micros); now += Double(micros) / 1_000_000 }
    }

    final class BatchCalls: @unchecked Sendable { var count = 0 }

    static let sliderAttributes = [
        kAXValueAttribute as String, kAXMinValueAttribute as String, kAXMaxValueAttribute as String,
    ]

    static func batchResult(_ answer: BatchAnswer) -> Result<[AnyObject], AXHelpers.AXStatusError> {
        switch answer {
        case .snapshot(let raw, let low, let high):
            return .success([NSNumber(value: raw), NSNumber(value: low), NSNumber(value: high)])
        case .failure:
            return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
        case .twoValuesOnly(let raw, let low):
            return .success([NSNumber(value: raw), NSNumber(value: low)])
        case .missingMaximum(let raw, let low):
            var status = AXError.cannotComplete
            return .success([NSNumber(value: raw), NSNumber(value: low), AXValueCreate(.axError, &status)!])
        }
    }
}
