@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// #1588 region rename. Values are the ones measured on Logic 13.0 (7801), ko, 2026-12-11:
// the region item's AXDescription is the region name, its first child is an AXTextField whose
// AXValue is NOT settable, and AXPress on that child focuses an inline editor AXTextField whose
// AXValue holds the current name and IS settable; AXConfirm commits it.

private let measuredName = "MIDI 리전"
private let measuredHelp = "리전은 1 마디 에서 시작하여 2 마디 에서 끝납니다., MIDI 리전. MIDI 노트 및 컨트롤러 이벤트를 포함합니다. "
private let newName = "R1588 테스트"

private func decode(_ s: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
}

private final class RenameFake: @unchecked Sendable {
    let builder = FakeAXRuntimeBuilder()
    var regions: [AXUIElement] = []
    var fields: [AXUIElement] = []
    let app: AXUIElement
    let editor: AXUIElement
    private let lock = NSLock()
    private var _actions: [String] = []
    private var _sets: [String] = []
    var actions: [String] { lock.withLock { _actions } }
    var sets: [String] { lock.withLock { _sets } }
    /// What Logic does on AXPress of a region's name field: open the editor (or not).
    var helpReads = 0
    var focusDuringEnumeration = false
    var reportsNoFocus = false
    var opensEditor = true
    /// What Logic does on AXConfirm: commit the editor's value to the region (or not).
    var commits = true
    /// Value the editor shows when it opens; nil = the region's current name.
    var editorValue: String?
    var switchAfterSet = false
    /// On AXConfirm, replace the edited element with a DIFFERENT element carrying the new name.
    var swapOnConfirm = false
    var content: AXUIElement!
    private var editing: AXUIElement?

    init(regions specs: [(name: String, help: String, y: CGFloat)]) {
        app = builder.element(1_000)
        editor = builder.element(9_000)
        let window = builder.element(1_001)
        let rail = builder.element(1_002)
        let content = builder.element(1_003)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setAttribute(rail, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(rail, kAXDescriptionAttribute as String, "트랙 헤더")
        let headers = (0..<2).map { idx -> AXUIElement in
            let el = builder.element(2_000 + idx)
            builder.setAttribute(el, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(el, kAXPositionAttribute as String, axPoint(0, 100 + CGFloat(idx) * 40))
            builder.setAttribute(el, kAXSizeAttribute as String, axSize(200, 40))
            return el
        }
        builder.setChildren(rail, headers)
        builder.setAttribute(content, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(content, kAXDescriptionAttribute as String, "트랙 콘텐츠")
        for (idx, spec) in specs.enumerated() {
            let item = builder.element(3_000 + idx)
            let field = builder.element(4_000 + idx)
            builder.setAttribute(item, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(item, kAXDescriptionAttribute as String, spec.name)
            builder.setAttribute(item, kAXHelpAttribute as String, spec.help)
            builder.setAttribute(item, kAXPositionAttribute as String, axPoint(240 + CGFloat(idx) * 10, spec.y))
            builder.setAttribute(item, kAXSizeAttribute as String, axSize(100, 24))
            builder.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
            builder.setAttribute(field, kAXDescriptionAttribute as String, spec.name)
            builder.setChildren(item, [field])
            regions.append(item)
            fields.append(field)
        }
        builder.setChildren(content, regions)
        self.content = content
        builder.setChildren(window, [rail, content])
        builder.setAttribute(editor, kAXRoleAttribute as String, kAXTextFieldRole as String)
        builder.setAttributeSettable(editor, kAXValueAttribute as String, true)
    }

    func runtime(pressAnswered: Bool = true) -> AXLogicProElements.Runtime {
        builder.makeLogicRuntime(
            appElement: app,
            attributeValueResultHandler: { [self] _, key in
                if reportsNoFocus, key == kAXFocusedUIElementAttribute as String,
                   builder.attributeValue(app, key) == nil {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                if key == kAXHelpAttribute as String {
                    helpReads += 1
                    if focusDuringEnumeration {
                        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, editor)
                    }
                }
                return nil
            },
            setAttributeHandler: { [self] element, attribute, value in
                lock.withLock { _sets.append(attribute) }
                builder.setAttribute(element, attribute, value)
                if switchAfterSet { builder.setAttribute(app, kAXFocusedUIElementAttribute as String, fields[0]) }
                return true
            },
            performActionHandler: { [self] element, action in
                lock.withLock { _actions.append(action) }
                if action == kAXConfirmAction as String, CFEqual(element, editor) {
                    builder.removeAttribute(app, kAXFocusedUIElementAttribute as String)
                }
                if action == kAXPressAction as String, opensEditor,
                   let idx = fields.firstIndex(where: { CFEqual($0, element) }) {
                    let current = builder.attributeValue(regions[idx], kAXDescriptionAttribute as String) as? String ?? ""
                    builder.setAttribute(editor, kAXValueAttribute as String, editorValue ?? current)
                    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, editor)
                    builder.setAttribute(regions[idx], kAXSelectedAttribute as String, true)
                    builder.setAttribute(editor, kAXParentAttribute as String, regions[idx])
                    editing = regions[idx]
                    return pressAnswered
                } else if action == kAXConfirmAction as String, CFEqual(element, editor), swapOnConfirm, let editing {
                    let value = builder.attributeValue(editor, kAXValueAttribute as String) as? String ?? ""
                    let other = builder.element(5_000)
                    for key in [kAXRoleAttribute, kAXHelpAttribute, kAXPositionAttribute, kAXSizeAttribute] as [CFString] {
                        if let v = builder.attributeValue(editing, key as String) { builder.setAttribute(other, key as String, v) }
                    }
                    builder.setAttribute(other, kAXDescriptionAttribute as String, value)
                    builder.setChildren(content, [other])
                } else if action == kAXConfirmAction as String, CFEqual(element, editor), commits, let editing {
                    let value = builder.attributeValue(editor, kAXValueAttribute as String) as? String ?? ""
                    builder.setAttribute(editing, kAXDescriptionAttribute as String, value)
                } else if action == kAXCancelAction as String, CFEqual(element, editor) {
                    builder.removeAttribute(app, kAXFocusedUIElementAttribute as String)
                }
                return true
            }
        )
    }
}

private func params(track: Int = 0, bar: Int = 1, expected: String = measuredName, name: String = newName) -> [String: String] {
    ["track": String(track), "start_bar": String(bar), "current_name": expected, "name": name, "replace_existing": "true"]
}

@Suite("Issue1588 region rename")
struct Issue1588RegionRenameTests {
    @Test func noFocusBeforeAndAfterTheOwnedEditor() async {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.reportsNoFocus = true
        let window = fake.builder.element(1_001)
        fake.builder.setAttribute(fake.app, kAXWindowsAttribute, [window])
        fake.builder.setAttribute(fake.app, kAXFocusedWindowAttribute, window)
        fake.builder.setAttribute(window, kAXTitleAttribute, "Session.logicx - Tracks")
        let logic = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: fake.runtime().ax, onScreenWindowList: { [] })
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: logic, settle: {})
        #expect(decode(result.message)["state"] as? String == "A")
        #expect(fake.actions == [kAXPressAction as String, kAXConfirmAction as String])
    }

    @Test("renames the named region and reads the new name back from a fresh enumeration", arguments: [true, false])
    func renamesAndReadsBack(answered: Bool) async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(pressAnswered: answered), settle: {})
        let body = decode(result.message)
        #expect(result.isSuccess)
        #expect(body["state"] as? String == "A")
        #expect(body["observed"] as? String == newName)
        #expect(try #require(body["write_attempted"] as? Bool))
        #expect(fake.actions == [kAXPressAction as String, kAXConfirmAction as String])
    }

    @Test("the current name alone never authorizes an overwrite")
    func overwriteRequiresConfirmation() async throws {
        let flags: [String?] = [nil, "false", "yes", "1", "TRUE"]
        for flag in flags {
            let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
            var request = params()
            request["replace_existing"] = flag
            let result = await AccessibilityChannel.defaultRenameRegion(
                params: request, runtime: fake.runtime(), settle: {})
            let body = decode(result.message)
            #expect(!result.isSuccess)
            #expect(body["error"] as? String == "slot_occupied")
            #expect(!(try #require(body["write_attempted"] as? Bool)))
            #expect(fake.actions.isEmpty)
            #expect(fake.sets.isEmpty)
        }
    }

    @Test("an unchanged name is verified without confirmation or opening the editor")
    func unchangedName() async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        var request = params(name: measuredName)
        request.removeValue(forKey: "replace_existing")
        let result = await AccessibilityChannel.defaultRenameRegion(
            params: request, runtime: fake.runtime(), settle: {})
        let body = decode(result.message)
        #expect(body["state"] as? String == "A")
        #expect(body["observed"] as? String == measuredName)
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(fake.actions.isEmpty)
        #expect(fake.sets.isEmpty)
    }

    @Test("a different current name is refused before any press")
    func expectedNameMismatchRefused() async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        let result = await AccessibilityChannel.defaultRenameRegion(
            params: params(expected: "Other"), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        #expect(!(try #require(decode(result.message)["write_attempted"] as? Bool)))
        #expect(fake.actions.isEmpty)
        #expect(fake.sets.isEmpty)
    }

    @Test("two regions in the same slot are ambiguous and refused before any press")
    func ambiguousSlotRefused() async {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108), (measuredName, measuredHelp, 110)])
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        #expect(decode(result.message)["observed_names"] as? [String] == [measuredName, measuredName])
        #expect(fake.actions.isEmpty)
    }

    @Test("no region at the slot is refused")
    func emptySlotRefused() async {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(track: 1), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        #expect(fake.actions.isEmpty)
    }

    @Test("no editor opening means no value is written")
    func noEditorNoWrite() async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.opensEditor = false
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        #expect(!(try #require(decode(result.message)["write_attempted"] as? Bool)))
        #expect(fake.sets.isEmpty)
    }

    @Test(arguments: ["active", "unreadable", "duringEnumeration"])
    func checkFocusBeforeHelpAndBeforePress(fault: String) async {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.focusDuringEnumeration = fault == "duringEnumeration"
        if !fake.focusDuringEnumeration {
            let focus = fault == "active" ? fake.editor : fake.builder.element(9_002)
            fake.builder.setAttribute(fake.app, kAXFocusedUIElementAttribute as String, focus)
        }
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        if !fake.focusDuringEnumeration { #expect(fake.helpReads == 0) }
        #expect(fake.actions.isEmpty)
    }

    @Test func unknownCompetitorCannotProveWindowEditorOwnership() async {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108), (measuredName, measuredHelp, 148)])
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {
            fake.builder.setAttribute(fake.editor, kAXParentAttribute as String, fake.builder.element(1_001))
            fake.builder.setAttribute(fake.editor, kAXPositionAttribute as String, axPoint(242, 110))
            fake.builder.setAttribute(fake.editor, kAXSizeAttribute as String, axSize(90, 20))
            fake.builder.removeAttribute(fake.regions[1], kAXPositionAttribute as String)
        })
        #expect(!result.isSuccess)
        #expect(fake.sets.isEmpty)
        #expect(fake.actions == [kAXPressAction as String])
    }

    @Test("an editor already open before the press is refused without pressing")
    func priorEditorRefused() async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.builder.setAttribute(fake.app, kAXFocusedUIElementAttribute as String, fake.editor)
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        #expect(fake.actions.isEmpty)
        #expect(fake.sets.isEmpty)
    }

    @Test("a region whose midpoint lies in no header is not bound to a track and is refused")
    func unboundRegionRefused() async {
        // Mid y 212 is below both headers (100-140, 140-180); the nearest-header rule calls it track 1.
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 200)])
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(track: 1), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        #expect(fake.actions.isEmpty)
    }

    @Test("a different element carrying the new name in the slot is not State A")
    func differentElementIsNotStateA() async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.swapOnConfirm = true
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {})
        let body = decode(result.message)
        let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["success"] as? Bool)))
    }

    @Test(arguments: ["same", "different", "deselected", "afterSet"])
    func unrelatedEditorIsNeverWrittenConfirmedOrCancelled(fault: String) async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.switchAfterSet = fault == "afterSet"
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {
            if fault == "afterSet" { return }
            if fault == "deselected" {
                fake.builder.setAttribute(fake.regions[0], kAXSelectedAttribute as String, false)
                return
            }
            let foreign = fake.builder.element(9_001)
            fake.builder.setAttribute(foreign, kAXRoleAttribute as String, kAXTextFieldRole as String)
            fake.builder.setAttribute(foreign, kAXValueAttribute as String, fault == "same" ? measuredName : "Other")
            fake.builder.setAttributeSettable(foreign, kAXValueAttribute as String, true)
            fake.builder.setAttribute(fake.app, kAXFocusedUIElementAttribute as String, foreign)
        })
        #expect(decode(result.message)["state"] as? String != "A")
        #expect(fake.actions == [kAXPressAction as String])
        #expect(fake.sets.count == (fault == "afterSet" ? 1 : 0))
    }

    @Test("an editor opened on the wrong name is cancelled and verified closed")
    func wrongEditorIsCancelled() async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.editorValue = "Other"
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {})
        #expect(!result.isSuccess)
        #expect(fake.actions == [kAXPressAction as String, kAXCancelAction as String])
        #expect(try #require(decode(result.message)["editor_closed"] as? Bool))
        #expect(fake.sets.isEmpty)
    }

    @Test("a cancelled request does not press")
    func cancelledDoesNotPress() async {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        let runtime = fake.runtime()
        let task = Task { () -> ChannelResult in
            while !Task.isCancelled { await Task.yield() }
            return await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: runtime, settle: {})
        }
        task.cancel()
        let result = await task.value
        #expect(decode(result.message)["error"] as? String == "cancelled")
        #expect(fake.actions.isEmpty)
    }

    @Test("a commit Logic did not apply is State B readback_mismatch")
    func uncommittedIsStateB() async throws {
        let fake = RenameFake(regions: [(measuredName, measuredHelp, 108)])
        fake.commits = false
        let result = await AccessibilityChannel.defaultRenameRegion(params: params(), runtime: fake.runtime(), settle: {})
        let body = decode(result.message)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["success"] as? Bool)))
        #expect(body["observed"] as? String == measuredName)
    }

    @Test("logic_edit.rename_region is registered and routed to region.rename")
    func registeredAndRouted() throws {
        let spec = OperationRegistry.spec(tool: "logic_edit", command: "rename_region")
        #expect(spec?.verification == .readbackRequired)
        #expect(spec?.mutability == .mutating)
        let allowsReplacement = try #require(spec?.allowedParams.contains("replace_existing"))
        #expect(allowsReplacement)
        #expect(ChannelRouter.routingTable["region.rename"] == [.accessibility])
    }

    @Test("only a literal boolean can authorize the routed rename")
    func routesConfirmation() async {
        let router = ChannelRouter()
        let channel = MockChannel(id: .accessibility)
        await router.register(channel)
        let cache = StateCache()
        var request: [String: Value] = [
            "track": .int(0), "start_bar": .int(1), "current_name": .string(measuredName), "name": .string(newName),
        ]
        let flags: [Value?] = [.string("true"), .int(1), nil, .bool(false), .bool(true)]
        for flag in flags {
            request["replace_existing"] = flag
            _ = await EditDispatcher.handle(command: "rename_region", params: request, router: router, cache: cache)
        }
        let calls = await channel.executedOps
        let forwarded = calls.map { $0.1["replace_existing"] ?? "missing" }
        #expect(forwarded == ["false", "false", "true"])
    }

    @Test("rename_region validates its parameters before routing")
    func dispatcherValidates() async throws {
        let router = ChannelRouter()
        let cache = StateCache()
        let missing = await EditDispatcher.handle(command: "rename_region",
            params: ["track": .int(0), "start_bar": .int(1), "name": .string("X")], router: router, cache: cache)
        #expect(try #require(missing.isError))
        let control = await EditDispatcher.handle(command: "rename_region",
            params: ["track": .int(0), "start_bar": .int(1), "current_name": .string(measuredName), "name": .string("a\nb")],
            router: router, cache: cache)
        #expect(try #require(control.isError))
    }
}
