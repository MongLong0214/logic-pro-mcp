@preconcurrency import ApplicationServices
import Testing
@testable import LogicProMCP

/// #2075: Logic replaces elements while a program walks through its window (LB-251). In this window an element is dead
/// once more than `life` readings have passed since it was fetched as somebody's child.
@Suite("#2075 areas of a window whose elements die during a walk")
struct Issue2075LandmarkSearchTests {
    private final class Window: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let root: AXUIElement, content: AXUIElement, rail: AXUIElement, row: AXUIElement, mixer: AXUIElement, area: AXUIElement
        private let lock = NSLock()
        private let life = 40
        private var reads = 0
        private var fetched: [(element: AXUIElement, at: Int)] = []
        private var children: [(element: AXUIElement, list: [AXUIElement])] = []

        init(mixerShown: Bool, mixerFirst: Bool) {
            let b = builder
            func group(_ id: Int, _ description: String?, role: String = kAXGroupRole as String) -> AXUIElement {
                let element = b.element(id)
                b.setRole(element, role)
                if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
                return element
            }
            root = group(1, nil, role: kAXWindowRole as String)
            let tracks = group(2, nil)
            content = group(3, AXLocalePolicy.trackContentExplicit.canonical)
            rail = group(4, AXLocalePolicy.trackHeadersDescription.canonical)
            row = group(5, nil, role: kAXLayoutItemRole as String)
            mixer = group(6, AXLocalePolicy.mixerNamedElement.canonical)
            area = group(7, AXLocalePolicy.mixerNamedElement.canonical, role: kAXLayoutAreaRole as String)
            children = [(tracks, [rail, content]), (rail, [row]), (content, []), (row, []), (mixer, [area])]
            var strips: [AXUIElement] = []
            for index in 0..<20 {
                let strip = group(100 + index, nil, role: kAXLayoutItemRole as String)
                let slots = (0..<5).map { group(1000 + index * 10 + $0, "slot") }
                children.append((strip, slots))
                children += slots.map { ($0, []) }
                strips.append(strip)
            }
            children.append((area, strips))
            children.append((root, !mixerShown ? [tracks] : mixerFirst ? [mixer, tracks] : [tracks, mixer]))
        }

        private func isDead(_ element: AXUIElement) -> Bool {
            reads += 1
            guard let at = fetched.last(where: { CFEqual($0.element, element) })?.at else { return false }
            return reads - at > life
        }

        private func read(_ element: AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
            lock.withLock {
                if isDead(element) { return .failure(.init(raw: AXError.invalidUIElement.rawValue)) }
                let list = children.first { CFEqual($0.element, element) }?.list ?? []
                fetched += list.map { ($0, reads) }
                return .success(list)
            }
        }

        var runtime: AXLogicProElements.Runtime {
            let dead: @Sendable (AXUIElement) -> Bool = { [self] element in lock.withLock { isDead(element) } }
            return builder.makeLogicRuntime(
                appElement: root,
                attributeValueHandler: { element, _ in dead(element) ? .some(nil) : nil },
                attributeValueResultHandler: { element, _ in
                    dead(element) ? .failure(.init(raw: AXError.invalidUIElement.rawValue)) : nil
                },
                childrenHandler: { [self] element in (try? read(element).get()) ?? [] },
                childrenResultHandler: { [self] element in read(element) },
                setAttributeHandler: nil,
                performActionHandler: nil
            )
        }
    }

    static let windows = [(false, false), (true, false), (true, true)]

    /// The control: collecting every group first and reading the descriptions afterwards, as the code did until 3.24.0.
    @Test(arguments: windows)
    func collectingFirstLosesTheAreaOnlyWhileTheMixerIsShown(_ mixerShown: Bool, _ mixerFirst: Bool) {
        let window = Window(mixerShown: mixerShown, mixerFirst: mixerFirst), ax = window.runtime.ax
        let groups = AXHelpers.findAllDescendants(
            of: window.root, role: kAXGroupRole, maxDepth: 14, outsideContentTables: true, runtime: ax)
        let found = groups.contains { AXLocalePolicy.trackContentExplicit.containsNormalized(AXHelpers.getDescription($0, runtime: ax)) }
        if mixerShown { #expect(!found) } else { #expect(found) }
    }

    @Test(arguments: windows)
    func trackContentIsFoundWithAndWithoutTheMixer(_ mixerShown: Bool, _ mixerFirst: Bool) throws {
        let window = Window(mixerShown: mixerShown, mixerFirst: mixerFirst), runtime = window.runtime
        let content = try AccessibilityChannel.trackContent(in: window.root, runtime: runtime).get()
        #expect(CFEqual(content, window.content))
        #expect(AXHelpers.answers(content, runtime: runtime.ax))
    }

    @Test(arguments: windows)
    func trackRailIsReadWithAndWithoutTheMixer(_ mixerShown: Bool, _ mixerFirst: Bool) throws {
        let window = Window(mixerShown: mixerShown, mixerFirst: mixerFirst), runtime = window.runtime
        var failures: [AXLogicProElements.TrackRailFailure] = []
        let read = AXLogicProElements.allTrackHeadersRead(in: window.root, runtime: runtime, observingFailure: { failures.append($0) })
        guard case .read(let rows) = read else { Issue.record("rail not read: \(failures)"); return }
        #expect(rows.count == 1 && CFEqual(rows[0], window.row))
        #expect(failures.isEmpty)
        let rail = try #require(AXLogicProElements.trackHeadersLandmark(in: window.root, runtime: runtime.ax))
        #expect(CFEqual(rail, window.rail))
    }

    @Test(arguments: [false, true])
    func mixerIsFoundWithoutWalkingItsStrips(_ mixerFirst: Bool) {
        let window = Window(mixerShown: true, mixerFirst: mixerFirst), runtime = window.runtime
        guard case .found(let area) = AXLogicProElements.mixerAreaLookup(in: window.root, runtime: runtime) else {
            Issue.record("Mixer not found"); return
        }
        #expect(CFEqual(area, window.area))
    }

    @Test func missingAreaSaysWhatWasThere() {
        let window = Window(mixerShown: false, mixerFirst: false), runtime = window.runtime
        window.builder.setAttribute(window.content, kAXDescriptionAttribute as String, "Something else")
        guard case .failure(let error) = AccessibilityChannel.trackContent(in: window.root, runtime: runtime) else {
            Issue.record("found an area that is not there"); return
        }
        #expect(error.message.contains("Something else"))
    }
}
