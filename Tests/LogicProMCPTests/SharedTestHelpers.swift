@preconcurrency import ApplicationServices
import CoreMIDI
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Some CI and agent sandboxes deny LaunchServices process inspection and the CoreMIDI
/// service connection, so tests that need either are skipped there and remain live
/// qualification instead. A sandbox announces itself by exporting a seatbelt marker.
///
/// The marker's own name is not written here: this repository's public-surface check
/// forbids naming the tooling that produced a build, and a test helper has no reason to.
/// Set `LOGIC_MCP_SANDBOX=seatbelt` to opt in explicitly on any host.
let restrictedSandboxActive: Bool = {
    let env = ProcessInfo.processInfo.environment
    if env["LOGIC_MCP_SANDBOX"] == "seatbelt" { return true }
    return env.contains { $0.key.hasSuffix("_SANDBOX") && $0.value == "seatbelt" }
}()
let processInspectionUnavailableInSandbox: ConditionTrait = .disabled(
    if: restrictedSandboxActive,
    "This sandbox traps LaunchServices process inspection; the behaviour remains live qualification."
)
/// Real-CoreMIDI tests take the machine-wide virtual MIDI ownership locks, which a running
/// server needs, so they run only when `LPM_REAL_COREMIDI=1` is set or in release-qualify's live
/// release lane (`LOGIC_PRO_MCP_RUN_LIVE_QA=1`), which lists them in Tests/not-run-on-hosted.json.
let coreMIDIUnavailableInSandbox: ConditionTrait = .enabled(
    if: !restrictedSandboxActive
        && (ProcessInfo.processInfo.environment["LPM_REAL_COREMIDI"] == "1"
            || ProcessInfo.processInfo.environment["LOGIC_PRO_MCP_RUN_LIVE_QA"] == "1"),
    "Real CoreMIDI runs only with LPM_REAL_COREMIDI=1 outside a CoreMIDI-denying sandbox."
)

/// Independently ask whether CoreMIDI will hand THIS process a client right now,
/// returning the refusal status or nil when it will.
///
/// The production smoke tests need this because a client-creation failure has two
/// very different causes and only one of them is a defect. A sandbox trait cannot
/// separate them: it is evaluated before the test and only knows about sandboxes.
///
/// Those tests used to accept a single hardcoded status (-50, what a CI runner
/// returns) as "the environment cannot answer". That named one instance of the
/// condition rather than the condition, so any other environmental refusal read as
/// a product failure. Measured on a developer host: `MIDIClientCreate` returns -2
/// during a full suite run while MIDIServer is cycling — and MIDIServer can also
/// die outright, with a crash report to show for it, after which every client
/// creation in every process fails until it comes back.
///
/// A post-failure probe alone is not independent causation: a broken product
/// start can poison the shared service and make that immediate probe fail too.
/// Production smoke tests therefore retain this result *before* their product
/// path and compare it with a second probe after a client-creation failure.
func coreMIDIRefusesAClientRightNow() -> OSStatus? {
    var client = MIDIClientRef()
    let status = MIDIClientCreate("LogicProMCP-availability-probe" as CFString, nil, nil, &client)
    guard status != noErr else {
        MIDIClientDispose(client)
        return nil
    }
    return status
}

/// An environmental refusal may excuse a smoke-test client-creation failure
/// only when a CoreMIDI refusal was already observable before the product start
/// ran and remains observable after it. A healthy preflight that turns into a
/// refusal is never excused: the product path may have caused it (or the host
/// changed underneath it), and either way the smoke test did not establish a
/// pre-existing environmental limitation.
func coreMIDIRefusalPredatedProductStart(before: OSStatus?, after: OSStatus?) -> Bool {
    before != nil && after != nil
}

/// Report a production smoke test that could not run because CoreMIDI refused
/// this process a client. Loud on stdout: a silent return is indistinguishable
/// from a test that actually exercised the path.
func reportCoreMIDIUnavailable(
    _ test: String,
    startStatus: OSStatus,
    preflightProbeStatus: OSStatus,
    postFailureProbeStatus: OSStatus
) {
    print(
        "SKIPPED \(test): CoreMIDI refused a client to this process "
            + "before and after the product path (preflight \(preflightProbeStatus), "
            + "start status \(startStatus), post-failure probe \(postFailureProbeStatus)). "
            + "The path could not be qualified on this host."
    )
}

/// PRD-007 — live AX header-scan fixture for `.corroborated` ops.
///
/// Mirrors `AXLogicProElements.trackNames()`'s shape (`[Int: String]?`, nil ==
/// unreadable). Seed-set ops (`tracks.delete` / `duplicate` / `set_instrument`,
/// `logic_plugins.insert_verified`) refuse a bare index, so any deterministic
/// test that wants one of them to REACH the router must supply both this scan
/// and a matching `expected_name` — exactly what a real caller must now do.
func sharedLiveTrackNames(_ names: [Int: String]) -> @Sendable () -> [Int: String]? {
    { names }
}

/// What `nav.get_markers` answers when the Marker List reads back `markers`.
func sharedMarkersJSON(_ markers: [MarkerState]) -> String {
    // Encoding a value of plain strings and integers cannot fail.
    String(decoding: (try? JSONEncoder().encode(markers)) ?? Data(), as: UTF8.self)
}

/// Extract text from a CallTool.Result, supporting both .text and .resource content types.
func sharedToolText(_ result: CallTool.Result) -> String {
    guard let first = result.content.first else { return "" }
    switch first {
    case .text(let text, _, _):
        return text
    case .resource(let resource, _, _):
        return resource.text ?? ""
    default:
        return ""
    }
}

/// Extract text from a ReadResource.Result.
func sharedResourceText(_ result: ReadResource.Result) -> String {
    guard let content = result.contents.first else { return "" }
    return content.text ?? ""
}

/// Parse a string as generic JSON.
func sharedParseJSON(_ text: String) throws -> Any {
    try JSONSerialization.jsonObject(with: Data(text.utf8))
}

/// Try to parse a string as a top-level JSON object.
func sharedJSONObject(_ text: String) -> [String: Any]? {
    (try? sharedParseJSON(text)) as? [String: Any]
}

/// Try to parse a string as a top-level JSON array.
func sharedJSONArray(_ text: String) -> [[String: Any]]? {
    (try? sharedParseJSON(text)) as? [[String: Any]]
}

/// Actor that records server lifecycle events for runtime-override tests.
actor SharedServerStartRecorder {
    var events: [String] = []
    func record(_ event: String) { events.append(event) }
    func snapshot() -> [String] { events }
}

extension StateCache {
    /// Another reading of one strip's level, as the poller brings it.
    func changeLevel(strip: Int, to level: String) {
        var strips = getChannelStrips()
        while strips.count <= strip { strips.append(ChannelStripState(trackIndex: strips.count)) }
        strips[strip].levelDB = level
        updateChannelStrips(strips)
    }
}

/// Logic's control bar with Play, Record and the playhead's bar and beat, as its default display shows
/// them. The caller puts `bar` into the arrange window's children.
struct FakeControlBar {
    let bar: AXUIElement
    private let builder: FakeAXRuntimeBuilder
    private let base: Int

    init(_ builder: FakeAXRuntimeBuilder, base: Int) {
        self.builder = builder
        self.base = base
        bar = builder.element(base)
        let group = builder.element(base + 3)
        let parts: [(Int, String, String)] = [
            (0, kAXGroupRole as String, "Control Bar"), (1, kAXCheckBoxRole as String, "Play"),
            (2, kAXCheckBoxRole as String, "Record"), (3, kAXGroupRole as String, "Playhead Position"),
            (4, kAXSliderRole as String, "Bar"), (5, kAXSliderRole as String, "Beat"),
        ]
        for (offset, role, name) in parts {
            builder.setAttribute(builder.element(base + offset), kAXRoleAttribute as String, role)
            builder.setAttribute(builder.element(base + offset), kAXDescriptionAttribute as String, name)
        }
        builder.setChildren(group, [builder.element(base + 4), builder.element(base + 5)])
        builder.setChildren(bar, [builder.element(base + 1), builder.element(base + 2), group])
        builder.setAttribute(builder.element(base + 2), kAXValueAttribute as String, NSNumber(value: 0))
        show(bar: 1, beat: 1, playing: false)
    }

    func show(bar: Int, beat: Int, playing: Bool) {
        builder.setAttribute(builder.element(base + 1), kAXValueAttribute as String, NSNumber(value: playing ? 1 : 0))
        builder.setAttribute(builder.element(base + 4), kAXValueAttribute as String, NSNumber(value: bar))
        builder.setAttribute(builder.element(base + 5), kAXValueAttribute as String, NSNumber(value: beat))
    }
}
