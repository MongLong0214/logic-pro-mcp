@preconcurrency import ApplicationServices
import Foundation
import Testing

/// Supply the independently observed Arrange/strip identity required by verified plug-in paths.
/// Older fixtures modelled only inserts; their unrelated slot assertions remain unchanged.
func addPluginTrackAssociation(
    _ builder: FakeAXRuntimeBuilder,
    window: AXUIElement,
    strip: AXUIElement,
    name: String = "Fixture Track",
    base: Int = 800_000
) {
    let headers = builder.element(base)
    let header = builder.element(base + 1)
    let nameField = builder.element(base + 2)
    builder.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
    builder.setAttribute(headers, kAXRoleAttribute as String, kAXGroupRole as String)
    builder.setAttribute(headers, kAXDescriptionAttribute as String, "트랙 헤더")
    builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
    builder.setAttribute(header, kAXDescriptionAttribute as String, "1개의 ‘\(name)’ 트랙")
    builder.setAttribute(header, kAXSelectedAttribute as String, true)
    builder.setChildren(headers, [header])
    builder.setAttribute(nameField, kAXRoleAttribute as String, kAXTextFieldRole as String)
    builder.setAttribute(nameField, kAXDescriptionAttribute as String, "이름")
    builder.setAttribute(nameField, kAXValueAttribute as String, name)
    let ax = builder.makeAXRuntime()
    for child in ax.children(strip)
        where AXHelpers.getRole(child, runtime: ax) == (kAXTextFieldRole as String)
            && AXLocalePolicy.mixerStripNameField.matches(AXHelpers.getDescription(child, runtime: ax), mode: .exact)
            && AXHelpers.getAttribute(child, kAXValueAttribute as String, runtime: ax) as String? == nil {
        builder.setAttribute(child, kAXValueAttribute as String, name)
    }
    builder.setChildren(window, [headers] + ax.children(window))
    builder.setChildren(strip, [nameField] + ax.children(strip))
}
@testable import LogicProMCP

/// A blocked osascript spawn fails the test that made it (the shared fixtures install this).
let installTestSpawnGuard: Void = {
    BoundedProcessRunner.blockedSpawnHandler = { arguments in
        Issue.record("A unit test tried to spawn osascript \(arguments.prefix(2)); inject a fake runtime.")
    }
}()

final class FakeAXRuntimeBuilder: @unchecked Sendable {
    init() { installTestSpawnGuard }
    private var elements: [Int: AXUIElement] = [:]
    // Fixtures write attributes from detached tasks (late UI landings) while the
    // code under test reads them, so every access goes through this lock.
    private let attributesLock = NSLock()
    private var attributeStorage: [Int: [String: Any]] = [:]
    private var settableAttributes: [Int: Set<String>] = [:]
    private var children: [Int: [AXUIElement]] = [:]
    private var actionNames: [Int: [String]] = [:]
    var controlBatchReadsEnabled = false
    var beforeBatchRead: (@Sendable (AXUIElement, [String]) -> Void)?
    private(set) var setCalls: [(elementID: Int, attribute: String)] = []
    /// Only the actions no handler of the test's own took: empty for a test that has one, whatever was pressed.
    private(set) var actionCalls: [(elementID: Int, action: String)] = []
    /// Every action, also those a test's own handler took.
    private(set) var allActionCalls: [(elementID: Int, action: String)] = []

    func routingMenuLeaf(_ id: Int, _ title: String) -> AXUIElement {
        let leaf = element(id)
        setRole(leaf, kAXMenuItemRole as String)
        setAttribute(leaf, kAXTitleAttribute as String, title)
        setAttribute(leaf, kAXEnabledAttribute as String, true)
        setChildren(leaf, [])
        return leaf
    }

    func element(_ id: Int) -> AXUIElement {
        if let element = elements[id] {
            return element
        }

        let element = AXUIElementCreateApplication(pid_t(id + 1000))
        elements[id] = element
        return element
    }

    // Opt in only for fixtures modelling linked track strips. Keep this
    // relationship in the backing store so it adds no synthetic AX reads.
    private var linkedMixer: (id: Int, pairs: [(Int, AXUIElement)])?

    func linkMixerSelection(_ mixer: AXUIElement, headers: [AXUIElement], strips: [AXUIElement]) {
        let mapping = zip(headers, strips).map { (key(for: $0.0), $0.1) }
        let id = key(for: mixer)
        attributesLock.withLock { linkedMixer = (id, mapping) }
    }

    func installTrackMixer(window: AXUIElement, rail: AXUIElement, app: AXUIElement? = nil) {
        if let app {
            setRole(window, kAXWindowRole as String)
            setAttribute(window, kAXTitleAttribute as String, "Session - Tracks")
            setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Session.logicx")
            setAttribute(app, kAXWindowsAttribute as String, [window])
        }
        let mixer = element(8_700_000), toolbar = element(8_700_001), more = element(8_700_002)
        setRole(mixer, kAXGroupRole as String)
        setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
        setRole(toolbar, kAXGroupRole as String)
        setRole(more, kAXMenuButtonRole as String)
        setChildren(toolbar, [more])
        let ax = makeAXRuntime()
        let headers = ax.children(rail)
        let strips = headers.enumerated().map { offset, header -> AXUIElement in
            let strip = element(8_701_000 + 2 * offset), name = element(8_701_001 + 2 * offset)
            setRole(strip, kAXLayoutItemRole as String)
            setRole(name, kAXTextFieldRole as String)
            // Title-only menu fixtures also need the matching name field
            // that Logic exposes on the rail beside a visible Mixer.
            let controls = ax.children(header)
            if !controls.contains(where: { AXHelpers.getRole($0, runtime: ax) == kAXTextFieldRole as String }),
               let title = attributeValue(header, kAXTitleAttribute as String) as? String {
                let field = element(8_801_000 + offset)
                setRole(field, kAXTextFieldRole as String)
                setAttribute(field, kAXDescriptionAttribute as String, title)
                setChildren(field, [])
                setChildren(header, controls + [field])
            }
            if let field = ax.children(header).first(where: { AXHelpers.getRole($0, runtime: ax) == kAXTextFieldRole as String }),
               let label = AXHelpers.getDescription(field, runtime: ax) {
                setAttribute(name, kAXValueAttribute as String, label)
            }
            setChildren(name, [])
            setChildren(strip, [name])
            return strip
        }
        setChildren(mixer, strips)
        linkMixerSelection(mixer, headers: headers, strips: strips)
        let children = ax.children(window)
        if !children.contains(where: { CFEqual($0, mixer) }) { setChildren(window, children + [mixer, toolbar]) }
    }

    func setAttribute(_ element: AXUIElement, _ attribute: String, _ value: Any) {
        let elementKey = key(for: element)
        attributesLock.withLock { attributeStorage[elementKey, default: [:]][attribute] = value }
    }

    func setAttributeSettable(_ element: AXUIElement, _ attribute: String, _ isSettable: Bool) {
        let elementKey = key(for: element)
        if isSettable {
            settableAttributes[elementKey, default: []].insert(attribute)
        } else {
            settableAttributes[elementKey, default: []].remove(attribute)
        }
    }

    /// Wires AXParent on each child as well. A real AX tree always has it, and code that walks
    /// upward from a focused element (identity checks, window binding) reads it — a fixture that
    /// only sets children silently fails those walks and makes an identity guard look broken.
    func setChildren(_ element: AXUIElement, _ value: [AXUIElement]) {
        let elementKey = key(for: element)
        attributesLock.withLock { children[elementKey] = value }
        for child in value {
            setAttribute(child, kAXParentAttribute as String, element)
        }
    }

    private func storedChildren(_ elementKey: Int) -> [AXUIElement]? { attributesLock.withLock { children[elementKey] } }

    /// The roles Logic's menu bar has: bar, bar item, and items below it.
    func setMenuRoles(bar: AXUIElement, menu: AXUIElement, items: [AXUIElement]) {
        setAttribute(bar, kAXRoleAttribute as String, kAXMenuBarRole as String)
        setAttribute(menu, kAXRoleAttribute as String, kAXMenuBarItemRole as String)
        for item in items { setAttribute(item, kAXRoleAttribute as String, kAXMenuItemRole as String) }
    }

    func setActionNames(_ element: AXUIElement, _ value: [String]) {
        actionNames[key(for: element)] = value
    }

    func attributeValue(_ element: AXUIElement, _ attribute: String) -> Any? {
        storedAttribute(element, attribute)
    }

    private func storedAttribute(_ element: AXUIElement, _ attribute: String) -> Any? {
        let elementKey = key(for: element)
        return attributesLock.withLock {
            if let value = attributeStorage[elementKey]?[attribute] { return value }
            guard attribute == kAXSelectedChildrenAttribute as String,
                  let linkedMixer, linkedMixer.id == elementKey else { return nil }
            return linkedMixer.pairs.compactMap { id, strip in
                (attributeStorage[id]?[kAXSelectedAttribute as String] as? NSNumber)?.boolValue == true ? strip : nil
            }
        }
    }

    func removeAttribute(_ element: AXUIElement, _ attribute: String) {
        let elementKey = key(for: element)
        _ = attributesLock.withLock { attributeStorage[elementKey]?.removeValue(forKey: attribute) }
    }

    func elementID(_ element: AXUIElement) -> Int {
        key(for: element)
    }

    func makeAXRuntime(appElement: AXUIElement? = nil) -> AXHelpers.Runtime {
        makeAXRuntime(appElement: appElement, setAttributeHandler: nil, performActionHandler: nil)
    }

    func makeAXRuntime(
        appElement: AXUIElement? = nil,
        appElementProvider: (@Sendable (pid_t) -> AXUIElement?)? = nil,
        attributeValueHandler: (@Sendable (AXUIElement, String) -> AnyObject??)? = nil,
        attributeValueResultHandler: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXHelpers.AXStatusError>?)? = nil,
        childrenHandler: (@Sendable (AXUIElement) -> [AXUIElement]?)? = nil,
        childrenResultHandler: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError>?)? = nil,
        actionNamesHandler: (@Sendable (AXUIElement) -> [String]?)? = nil,
        setAttributeHandler: (@Sendable (AXUIElement, String, CFTypeRef) -> Bool)?,
        performActionHandler: (@Sendable (AXUIElement, String) -> Bool)?,
        performActionResultHandler: (@Sendable (AXUIElement, String) -> Result<Void, AXHelpers.AXStatusError>)? = nil,
        elementAtPosition: (@Sendable (AXUIElement, CGPoint) -> Result<AXUIElement?, AXHelpers.AXStatusError>)? = nil,
        executeAppleScript: @escaping @Sendable (String) async -> ChannelResult = { _ in
            // Never the real AppleScript: it sends `tell application "Logic Pro"` and launches
            // the real app from a unit test (2026-12-19). A test that needs it injects its own.
            .error("AppleScript is not injected in this test fixture")
        }
    ) -> AXHelpers.Runtime {
        let batch: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError>)?
        if controlBatchReadsEnabled {
            batch = { [self] element, names in
                beforeBatchRead?(element, names)
                let id = key(for: element)
                let snapshot = attributesLock.withLock { attributeStorage[id] ?? [:] }
                var values: [AnyObject] = []
                for name in names {
                    // Children live separately from scalar attributes. A name
                    // census also batches AXRole and AXChildren in this runtime.
                    if name == kAXChildrenAttribute as String {
                        switch childrenResultHandler?(element) ?? .success(storedChildren(id) ?? []) {
                        case let .success(items): values.append(items as NSArray)
                        case let .failure(error): return .failure(error)
                        }
                    } else {
                        values.append(bridge(snapshot[name]) ?? NSNull())
                    }
                }
                return .success(values)
            }
        } else { batch = nil }
        return AXHelpers.Runtime(
            axApp: { [self] pid in
                appElementProvider?(pid) ?? appElement ?? element(0)
            },
            attributeValue: { [self] element, attribute in
                if let handled = attributeValueHandler?(element, attribute) {
                    return handled
                }
                if attribute == kAXWindowsAttribute as String,
                   storedAttribute(element, attribute) == nil {
                    return NSArray()
                }
                return bridge(storedAttribute(element, attribute))
            },
            attributeIsSettable: { [self] element, attribute in
                settableAttributes[key(for: element)]?.contains(attribute) ?? false
            },
            setAttributeValue: { [self] element, attribute, value in
                if let setAttributeHandler {
                    return setAttributeHandler(element, attribute, value)
                }
                setCalls.append((key(for: element), attribute))
                let elementKey = key(for: element)
                attributesLock.withLock { attributeStorage[elementKey, default: [:]][attribute] = value }
                return true
            },
            children: { [self] element in
                if let handled = childrenHandler?(element) {
                    return handled
                }
                return storedChildren(key(for: element)) ?? []
            },
            performAction: { [self] element, action in
                allActionCalls.append((key(for: element), action))
                if let performActionHandler {
                    return performActionHandler(element, action)
                }
                actionCalls.append((key(for: element), action))
                return true
            },
            childCount: { [self] element in
                storedChildren(key(for: element))?.count
            },
            actionNames: { [self] element in
                if let handled = actionNamesHandler?(element) { return handled }
                return actionNames[key(for: element)] ?? []
            },
            // Without this the status-preserving reader falls through to the REAL
            // `AXUIElementCopyAttributeValue` and asks the window server about a fake element, which
            // answers a genuine AX failure. Every fixture then reports "unreadable" for children it
            // plainly set, and the defect looks like a product bug. Supply the seam by default so no
            // fixture can reach the live API by omission.
            childrenResult: { [self] element in
                if let handled = childrenResultHandler?(element) {
                    return handled
                }
                return .success(storedChildren(key(for: element)) ?? [])
            },
            attributeValueResult: { [self] element, attribute in
                if let handled = attributeValueResultHandler?(element, attribute) {
                    return handled
                }
                if let handled = attributeValueHandler?(element, attribute) {
                    return .success(handled)
                }
                if attribute == kAXWindowsAttribute as String,
                   storedAttribute(element, attribute) == nil {
                    return .success(NSArray())
                }
                return .success(bridge(storedAttribute(element, attribute)))
            },
            performActionResult: performActionResultHandler,
            elementAtPosition: elementAtPosition,
            attributeValuesResult: batch
        )
    }

    func makeLogicRuntime(pid: pid_t? = 4242, appElement: AXUIElement? = nil) -> AXLogicProElements.Runtime {
        makeLogicRuntime(
            pid: pid,
            appElement: appElement,
            setAttributeHandler: nil,
            performActionHandler: nil
        )
    }

    func makeLogicRuntime(
        pid: pid_t? = 4242,
        appElement: AXUIElement? = nil,
        attributeValueHandler: (@Sendable (AXUIElement, String) -> AnyObject??)? = nil,
        attributeValueResultHandler: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXHelpers.AXStatusError>?)? = nil,
        childrenHandler: (@Sendable (AXUIElement) -> [AXUIElement]?)? = nil,
        childrenResultHandler: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError>?)? = nil,
        setAttributeHandler: (@Sendable (AXUIElement, String, CFTypeRef) -> Bool)?,
        performActionHandler: (@Sendable (AXUIElement, String) -> Bool)?,
        performActionResultHandler: (@Sendable (AXUIElement, String) -> Result<Void, AXHelpers.AXStatusError>)? = nil,
        executeAppleScript: @escaping @Sendable (String) async -> ChannelResult = { _ in
            // Never the real AppleScript: it sends `tell application "Logic Pro"` and launches
            // the real app from a unit test (2026-12-19). A test that needs it injects its own.
            .error("AppleScript is not injected in this test fixture")
        }
    ) -> AXLogicProElements.Runtime {
        AXLogicProElements.Runtime(
            logicProPID: { pid },
            ax: makeAXRuntime(
                appElement: appElement,
                attributeValueHandler: attributeValueHandler,
                attributeValueResultHandler: attributeValueResultHandler,
                childrenHandler: childrenHandler,
                childrenResultHandler: childrenResultHandler,
                setAttributeHandler: setAttributeHandler,
                performActionHandler: performActionHandler,
                performActionResultHandler: performActionResultHandler
            ),
            executeAppleScript: executeAppleScript
        )
    }

    private func key(for element: AXUIElement) -> Int {
        Int(bitPattern: Unmanaged.passUnretained(element).toOpaque())
    }

    private func bridge(_ value: Any?) -> AnyObject? {
        // An absent attribute must bridge to nil, not to NSNull. Swift will happily match
        // `Optional<Any>.none` against `as AnyObject` and hand back NSNull, so without this guard
        // every unset attribute reads as a present-but-malformed value. Code that fails closed on
        // malformed reads — which is the correct behaviour — then sees a blocking sheet on a window
        // that has none.
        guard let value else { return nil }
        switch value {
        case let value as String:
            return value as NSString
        case let value as NSNumber:
            // Before Bool: a number object that holds 0 or 1 also casts to Bool, and Logic's sliders answer numbers.
            return value
        case let value as Bool:
            return NSNumber(value: value)
        case let value as Int:
            return NSNumber(value: value)
        case let value as Double:
            return NSNumber(value: value)
        case let value as Float:
            return NSNumber(value: value)
        case let value as AXUIElement:
            return unsafeBitCast(value, to: AnyObject.self)
        case let value as AnyObject:
            return value
        default:
            return nil
        }
    }
}

// MARK: - Shared AX fixture builders (WS8c promotion / audit AC6)
// Promoted from Mixer123FixtureSupport so every AX test fixture shares ONE
// spelling of position/size/role/frame/button construction, collapsing the
// duplicated `setAttribute`/`kAXRole` clones that were file-private across the
// AX test files. axPoint/axSize are pure AXValue constructors (top-level, no
// builder state); the setters mutate a builder, so they hang off it as methods.

func axPoint(_ x: CGFloat, _ y: CGFloat) -> AXValue {
    var point = CGPoint(x: x, y: y)
    return AXValueCreate(.cgPoint, &point)!
}

func axSize(_ width: CGFloat, _ height: CGFloat) -> AXValue {
    var size = CGSize(width: width, height: height)
    return AXValueCreate(.cgSize, &size)!
}

extension FakeAXRuntimeBuilder {
    func setRole(_ element: AXUIElement, _ role: String) {
        setAttribute(element, kAXRoleAttribute as String, role)
    }

    func setFrame(
        _ element: AXUIElement,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat
    ) {
        setAttribute(element, kAXPositionAttribute as String, axPoint(x, y))
        setAttribute(element, kAXSizeAttribute as String, axSize(width, height))
    }

    func setNamedContainer(
        _ element: AXUIElement,
        role: String,
        description: String,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat
    ) {
        setRole(element, role)
        setAttribute(element, kAXDescriptionAttribute as String, description)
        setFrame(element, x: x, y: y, width: width, height: height)
    }

    func setButton(
        _ element: AXUIElement,
        description: String? = nil,
        title: String? = nil,
        help: String? = nil,
        value: Any? = nil,
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat
    ) {
        setRole(element, kAXButtonRole as String)
        if let description { setAttribute(element, kAXDescriptionAttribute as String, description) }
        if let title { setAttribute(element, kAXTitleAttribute as String, title) }
        if let help { setAttribute(element, kAXHelpAttribute as String, help) }
        if let value { setAttribute(element, kAXValueAttribute as String, value) }
        setFrame(element, x: x, y: y, width: width, height: height)
    }
}

/// The channel's own keys, and one of each kind it no longer posts for a command (#1516): plain letters, keypad and
/// punctuation keys, and Control. The input source and focus rules apply to every key, whichever operation uses it.
let keysOfEveryKind = CGEventChannel.keyMap.merging([
    "transport.pause": .keypad(65), "transport.resume": .keypad(76), "transport.rewind": .key(43), "transport.fast_forward": .key(47),
    "edit.bounce_in_place": .control(11), "view.toggle_mixer": .key(7), "view.toggle_piano_roll": .key(35), "view.toggle_library": .key(16),
    "view.toggle_score_editor": .key(45), "nav.zoom_to_fit": .key(6), "automation.toggle_view": .key(0),
]) { own, _ in own }

/// A Standard MIDI File of format 1 with two tracks of one note each.
let twoTrackMIDIFile: Data = {
    let track: [UInt8] = [0, 0x90, 60, 100, 0x83, 0x60, 0x80, 60, 0, 0, 0xFF, 0x2F, 0]
    let chunk = [0x4D, 0x54, 0x72, 0x6B, 0, 0, 0, UInt8(track.count)] + track
    return Data([0x4D, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 1, 0, 2, 0x01, 0xE0] + chunk + chunk)
}()

/// Each test owns its poll time. Only a requested sleep advances it.
final class TestReadbackClock: @unchecked Sendable {
    private let lock = NSLock()
    private var micros = 0
    var now: Double { lock.withLock { Double(micros) / 1_000_000 } }
    var timing: ReadbackPoll.Timing {
        .init(now: { self.now }, sleep: { delay in
            self.lock.withLock { self.micros += Int(delay) }
        })
    }
}
