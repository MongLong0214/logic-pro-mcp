import Darwin
import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

private final class ProcessRuntimeHarness: @unchecked Sendable {
    var pid: pid_t?
    var fallbackPID: pid_t?
    var running = false
    var activateCalls = 0
    var activateResult = true
    var bundleURL: URL?

    func runtime() -> ProcessUtils.Runtime {
        ProcessUtils.Runtime(
            logicProPID: { self.pid },
            fallbackLogicProPID: { self.fallbackPID },
            logicProRunning: { self.running },
            activateLogicPro: {
                self.activateCalls += 1
                return self.activateResult
            },
            logicIsFrontmost: { true },
            logicProBundleURL: { self.bundleURL }
        )
    }
}

private func makeBundleURL(version: String, build: String? = nil) throws -> URL {
    let bundleURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("app")
    let contentsURL = bundleURL.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)

    let plistURL = contentsURL.appendingPathComponent("Info.plist")
    var plist: [String: Any] = [
        "CFBundleIdentifier": "com.apple.logic10",
        "CFBundleName": "Logic Pro",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version,
    ]
    if let build { plist["CFBundleVersion"] = build }
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: plistURL)
    return bundleURL
}

@Test func testProcessUtilsRunAppKitExecutesOnMainThreadOrReturnsNil() async {
    let result: Bool? = await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
        DispatchQueue.global(qos: .userInitiated).async {
            let isMainThread = ProcessUtils.runAppKit { Thread.isMainThread }
            continuation.resume(returning: isMainThread)
        }
    }

    // In a test environment without an active runloop, runAppKit may return nil
    // (deadlock guard) or true (if runloop happens to be active). Both are correct.
    if let result {
        #expect(result)
    }
}

@Test func testProcessUtilsCurrentProcessMetricsAreNonNegative() {
    let metrics = ProcessUtils.currentProcessMetrics()

    #expect(metrics.memoryMB >= 0)
    #expect(metrics.cpuPercent >= 0)
    #expect(metrics.uptimeSec >= 0)
}

@Test func testProcessUtilsMarksZeroUptimeCPUAsWarmingUp() {
    let metrics = ProcessUtils.processMetricsForSample(
        cpuTimeSec: 0.144807,
        uptimeSec: 0.001,
        residentMemoryBytes: 18_559_795
    )

    #expect(metrics.memoryMB > 17)
    #expect(metrics.cpuPercent == 0)
    #expect(metrics.cpuPercentStatus == "warming_up")
    #expect(metrics.cpuSampleWindowSec == 0)
}

@Test func testProcessUtilsReportsSampledCPUWithExplicitUnits() {
    let metrics = ProcessUtils.processMetricsForSample(
        cpuTimeSec: 1.5,
        uptimeSec: 3.0,
        residentMemoryBytes: 0
    )

    #expect(metrics.cpuPercent == 50)
    #expect(metrics.cpuPercentStatus == "sampled")
    #expect(metrics.cpuPercentUnits == "single_core_lifetime_average")
    #expect(metrics.cpuSampleWindowSec == 3)
}

@Test func testProcessUtilsRuntimeControlsPIDAndRunningState() {
    let harness = ProcessRuntimeHarness()

    #expect(ProcessUtils.logicProPID(runtime: harness.runtime()) == nil)
    #expect(!(ProcessUtils.isLogicProRunning(runtime: harness.runtime())))

    harness.pid = 4242

    #expect(ProcessUtils.logicProPID(runtime: harness.runtime()) == 4242)
    #expect(ProcessUtils.isLogicProRunning(runtime: harness.runtime()))
}

@Test func testProcessUtilsFallsBackToSecondaryPIDSource() {
    let harness = ProcessRuntimeHarness()
    harness.fallbackPID = 63416

    #expect(ProcessUtils.logicProPID(runtime: harness.runtime()) == 63416)
    #expect(ProcessUtils.isLogicProRunning(runtime: harness.runtime()))
}

@Test func testProcessUtilsParsesLogicProPIDFromProcessListOutput() {
    let output = """
      101 /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder
    63416 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro
      303 /Applications/WebStorm.app/Contents/MacOS/webstorm
    """

    #expect(parseWithoutLiveProcesses(output) == 63416)
}

@Test func testProcessUtilsParsesLogicProPIDFromPgrepOutput() {
    let output = """
    7174 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro
    23187 /Applications/Logic Pro.app/Contents/PlugIns/LogicProThumbnailExtension.appex/Contents/MacOS/LogicProThumbnailExtension
    50950 osascript -e tell application "System Events" to get unix id of first application process whose name is "Logic Pro"
    """

    #expect(parseWithoutLiveProcesses(output) == 7174)
}

@Test(arguments: [
    "/Applications/Logic Pro.app/Contents/PlugIns/LogicProThumbnailExtension.appex/Contents/MacOS/LogicProThumbnailExtension",
    "/Applications/Logic Pro.app/Contents/MacOS/Logic Pro Helper",
    "/Applications/Logic Pro.app/Contents/PlugIns/Preview.appex/Contents/MacOS/Logic Pro",
    "osascript -e tell application \"Logic Pro\" to activate",
    "/bin/sh -c '/Applications/Logic Pro.app/Contents/MacOS/Logic Pro'",
    "/usr/bin/env /Applications/Logic Pro.app/Contents/MacOS/Logic Pro"
])
func testProcessUtilsRejectsHelpersAndCommandsThatOnlyMentionLogic(_ command: String) {
    #expect(parseWithoutLiveProcesses("2000000001 \(command)") == nil)
}

@Test func testProcessUtilsDoesNotPreferAThumbnailProcessBeforeTheMainExecutable() {
    let output = """
    2000000001 /Applications/Logic Pro.app/Contents/PlugIns/LogicProThumbnailExtension.appex/Contents/MacOS/LogicProThumbnailExtension
    2000000002 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro
    """
    #expect(parseWithoutLiveProcesses(output) == 2000000002)
}

@Test(arguments: LogicProVariantPolicy.records)
func testProcessUtilsAcceptsTheSupportedMainExecutableWithoutDependingOnItsInstallDirectory(_ variant: LogicProVariantRecord) {
    let app = URL(fileURLWithPath: variant.defaultInstallPath).lastPathComponent
    let executable = "/Volumes/Alternate Apps/\(app)/Contents/MacOS/\(variant.processName)"
    #expect(parseWithoutLiveProcesses("2000000002 \(executable)") == 2000000002)
}

@Test func testProcessUtilsParsesLogicProPIDFromWindowList() {
    let output: [[String: Any]] = [
        [
            kCGWindowOwnerName as String: "Finder",
            kCGWindowOwnerPID as String: NSNumber(value: 101),
        ],
        [
            kCGWindowOwnerName as String: "Logic Pro",
            kCGWindowOwnerPID as String: NSNumber(value: 7174),
            kCGWindowBounds as String: [
                "Width": NSNumber(value: 1600),
                "Height": NSNumber(value: 900),
            ],
        ],
    ]

    #expect(ProcessUtils.logicProPID(fromWindowList: output) == 7174)
}

@Test func testProcessUtilsIgnoresUnrelatedProcessListRows() {
    let output = """
      101 /Applications/Logicly.app/Contents/MacOS/Logicly
      303 /Applications/WebStorm.app/Contents/MacOS/webstorm
    """

    #expect(parseWithoutLiveProcesses(output) == nil)
}

@Test func testProcessUtilsParsesLogicProPIDFromCommandNameAndSuffixVariants() {
    #expect(parseWithoutLiveProcesses("7174 Logic Pro") == 7174)
    #expect(parseWithoutLiveProcesses("7175 /private/tmp/Logic Pro") == 7175)
    #expect(parseWithoutLiveProcesses("-1 /Applications/Logic Pro.app/Contents/MacOS/Logic Pro") == nil)
    #expect(parseWithoutLiveProcesses("abc /Applications/Logic Pro.app/Contents/MacOS/Logic Pro") == nil)
}

@Test func testProcessUtilsWindowListHandlesMissingBoundsAndRejectsZeroSizedWindows() {
    let zeroSized: [[String: Any]] = [
        [
            kCGWindowOwnerName as String: "Logic Pro",
            kCGWindowOwnerPID as String: NSNumber(value: 4000),
            kCGWindowBounds as String: [
                "Width": NSNumber(value: 0),
                "Height": NSNumber(value: 900),
            ],
        ],
    ]
    let missingBounds: [[String: Any]] = [
        [
            kCGWindowOwnerName as String: "Logic Pro",
            kCGWindowOwnerPID as String: 4001,
        ],
    ]

    #expect(ProcessUtils.logicProPID(fromWindowList: zeroSized) == nil)
    #expect(ProcessUtils.logicProPID(fromWindowList: missingBounds) == 4001)
}

@Test func testProcessUtilsActivateLogicProUsesInjectedRuntime() {
    let harness = ProcessRuntimeHarness()
    harness.activateResult = false

    let activated = ProcessUtils.activateLogicPro(runtime: harness.runtime())

    #expect(!(activated))
    #expect(harness.activateCalls == 1)
}

@Test func testProcessUtilsActivationFallsBackWhenAppKitActivationIsUnavailable() {
    var appKitCalls = 0
    var appleScriptCalls = 0

    let activated = ProcessUtils.activateLogicProWithFallback(
        appKitActivate: {
            appKitCalls += 1
            return nil
        },
        appleScriptActivate: {
            appleScriptCalls += 1
            return true
        }
    )

    #expect(activated)
    #expect(appKitCalls == 1)
    #expect(appleScriptCalls == 1)
}

@Test func testProcessUtilsActivationUsesAppleScriptWhenAppKitActivationFails() {
    var appleScriptCalls = 0

    let activated = ProcessUtils.activateLogicProWithFallback(
        appKitActivate: { false },
        appleScriptActivate: {
            appleScriptCalls += 1
            return true
        }
    )

    #expect(activated)
    #expect(appleScriptCalls == 1)
}

@Test func testProcessUtilsActivationReinforcesSuccessfulAppKitActivationWithAppleScript() {
    var appKitCalls = 0
    var appleScriptCalls = 0

    let activated = ProcessUtils.activateLogicProWithFallback(
        appKitActivate: {
            appKitCalls += 1
            return true
        },
        appleScriptActivate: {
            appleScriptCalls += 1
            return true
        }
    )

    #expect(activated)
    #expect(appKitCalls == 1)
    #expect(appleScriptCalls == 1)
}

@Test func testProcessUtilsLogicProVersionUsesInjectedBundleURL() throws {
    let harness = ProcessRuntimeHarness()
    harness.bundleURL = try makeBundleURL(version: "10.9.1")

    let version = ProcessUtils.logicProVersion(runtime: harness.runtime())

    #expect(version == "10.9.1")
}

@Test func testProcessUtilsLogicProBuildReadsCFBundleVersionNotTheMarketingVersion() throws {
    // The two keys are different facts and the reason this accessor exists is that they drift
    // apart: Logic ships updates that keep 12.3 and move the build. A test that only checked "some
    // string comes back" would pass on an accessor that read CFBundleShortVersionString, which is
    // exactly the mistake worth catching — so the fixture makes the two values distinguishable.
    let harness = ProcessRuntimeHarness()
    harness.bundleURL = try makeBundleURL(version: "12.3", build: "6674")

    #expect(ProcessUtils.logicProBuild(runtime: harness.runtime()) == "6674")
    #expect(ProcessUtils.logicProVersion(runtime: harness.runtime()) == "12.3")
}

@Test func testProcessUtilsLogicProBuildReturnsNilWhenTheKeyIsAbsent() throws {
    // A bundle with no CFBundleVersion must answer nil rather than falling back to the version.
    // `EventListReadbackCollector` turns that nil into `.unreadable`, and a fallback here would
    // hand it a build it never read.
    let harness = ProcessRuntimeHarness()
    harness.bundleURL = try makeBundleURL(version: "12.3")

    #expect(ProcessUtils.logicProBuild(runtime: harness.runtime()) == nil)
}

@Test func testProcessUtilsLogicProBuildReturnsNilWithoutBundleURL() {
    let harness = ProcessRuntimeHarness()

    #expect(ProcessUtils.logicProBuild(runtime: harness.runtime()) == nil)
}

@Test func testProcessUtilsLogicProVersionReturnsNilWithoutBundleURL() {
    let harness = ProcessRuntimeHarness()

    let version = ProcessUtils.logicProVersion(runtime: harness.runtime())

    #expect(version == nil)
}

@Test func testPermissionStatusAllGrantedSummaryOmitsRemediation() {
    let status = PermissionChecker.PermissionStatus(
        accessibility: true,
        automationLogicPro: true,
        systemEventsAutomation: .granted,
        postEventAccess: true
    )

    #expect(status.allGranted)
    #expect(status.summary.contains("Accessibility: granted"))
    #expect(status.summary.contains("Automation (Logic Pro): granted"))
    #expect(status.summary.contains("Automation (System Events): granted"))
    #expect(!(status.summary.contains("System Settings")))
}

@Test func testPermissionStatusSummaryTerminatesWithoutAutomationGuidance() {
    let status = PermissionChecker.PermissionStatus(accessibility: true, automationLogicPro: false)

    #expect(!(status.allGranted))
    #expect(status.summary.contains("Accessibility: granted"))
    #expect(status.summary.contains("Automation (Logic Pro): NOT GRANTED"))
    #expect(!(status.summary.contains("Accessibility → add your terminal app")))
    #expect(status.summary.contains("Outcome: terminal"))
    #expect(!(status.summary.contains("Automation → allow control of Logic Pro")))
    #expect(!(status.summary.contains("System Settings")))
}


/// Parsing tests must not depend on which processes own these PIDs on the host:
/// a live non-Logic process at PID 7174 used to make the parse fail.
private func parseWithoutLiveProcesses(_ output: String) -> pid_t? {
    ProcessUtils.parseLogicProPID(
        fromProcessList: output,
        identity: .init(bundleID: { _ in nil }, frontmostPID: { nil })
    )
}

@Test func aLiveNonLogicProcessAtAParsedPIDIsNotLogic() {
    let other = ProcessUtils.LiveIdentity(bundleID: { _ in "com.example.other" }, frontmostPID: { nil })
    #expect(ProcessUtils.parseLogicProPID(fromProcessList: "7174 Logic Pro", identity: other) == nil)
    #expect(parseWithoutLiveProcesses("7174 Logic Pro") == 7174)
}

@Test("A bundle is found from its executable when the launch services have no answer")
func bundleIDComesFromTheExecutable() {
    #expect(ProcessUtils.bundleID(ofExecutable: "/System/Applications/Calculator.app/Contents/MacOS/Calculator") == "com.apple.calculator")
    #expect(ProcessUtils.bundleID(ofExecutable: "/usr/bin/true") == nil)
    #expect(ProcessUtils.bundleID(ofExecutable: "/System/Applications/Missing.app/Contents/MacOS/Missing") == nil)
}
