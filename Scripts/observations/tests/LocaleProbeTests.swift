// macOS-only. The child is a copy of this fixture. Neither process opens Logic or sends AX requests.
import ApplicationServices
import Darwin
import Foundation

@main
struct LocaleProbeTests {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "--child" {
            alarm(12)
            FileHandle.standardOutput.write(Data([1]))
            _ = FileHandle.standardInput.readData(ofLength: 1)
            return
        }
        actionTests()
        menuInventoryTests()
        childReadTests()
        precondition(LogicProbeIdentity.windowReadFailure(.apiDisabled) == "Accessibility access is disabled for the probe")
        // A timeout or malformed success must not send the caller looking for a permission change.
        for status in [AXError.cannotComplete, .failure, .success] {
            precondition(LogicProbeIdentity.windowReadFailure(status) == "Cannot inspect the open project")
        }
        embeddedMenuContentTests()
        try surfaceTests()
        traversalIdentifiers()
        try italianBounce()
        try lookalikes()
        print("Checked surface identity, close ownership and baseline restoration.")
        try replacedExecutable()
        print("The loaded executable survived a path replacement and the probe rejected it.")
    }


    static func childReadTests() {
        func wrapped(_ status: AXError) -> AXValue {
            var error = status
            return AXValueCreate(.axError, &error)!
        }
        func recover(_ batch: [AnyObject]?, status: AXError = .success, inventory: Bool = false) -> [AXUIElement]? {
            LogicProbeIdentity.children(inventory: inventory, retry: { values in
                values = batch.map { $0 as CFArray }
                return status
            }) { _ in .failure }
        }

        let absent = wrapped(.noValue)
        precondition(recover([absent])?.isEmpty == true)
        precondition(recover([absent], inventory: true) == nil)
        let child = AXUIElementCreateApplication(getpid())
        let other = AXUIElementCreateSystemWide()
        let list = [child, other] as NSArray
        guard let rows = recover([list], inventory: true), rows.count == 2 else {
            preconditionFailure("the batch supplied two children")
        }
        precondition(CFEqual(rows[0], child) && CFEqual(rows[1], other))
        precondition(recover([NSArray()])?.isEmpty == true)
        precondition(recover([NSArray()], inventory: true) == nil)

        for error in [AXError.failure, .cannotComplete, .attributeUnsupported, .invalidUIElement, .success] {
            precondition(recover([wrapped(error)]) == nil)
        }
        precondition(recover([absent], status: .failure) == nil)
        precondition(recover([list], status: .cannotComplete) == nil)
        precondition(recover(nil) == nil && recover([]) == nil && recover([absent, list]) == nil)
        precondition(recover([NSNull()]) == nil && recover([[child, "wrong"] as NSArray]) == nil)
        var point = CGPoint.zero
        precondition(recover([AXValueCreate(.cgPoint, &point)!]) == nil)
        precondition(recover([absent], status: .noValue) == nil)
        precondition(LogicProbeIdentity.children(inventory: false, retry: { _ in
            preconditionFailure("a failed read with a payload is inconsistent")
        }) { raw in
            raw = list
            return .failure
        } == nil)
        for status in [AXError.cannotComplete, .invalidUIElement] {
            precondition(LogicProbeIdentity.children(inventory: false, retry: { _ in
                preconditionFailure("only a failed single read can use the batch")
            }) { _ in status } == nil)
        }
    }

    static func menuInventoryTests() {
        // One role-less entry between two real commands. A blank entry must
        // have a readable, empty child list. Missing evidence is not enough.
        func inventory(_ changed: String = "", status: AXError = .success, value: CFTypeRef? = nil) -> [Int]? {
            var roles = 0
            return LogicProbeIdentity.menuEntries([1, 2, 3], below: "AXMenu") { item, key, out in
                if item != 2 {
                    precondition(key == "AXRole")
                    out = "AXMenuItem" as NSString
                    return .success
                }
                if key == "AXRole" { roles += 1 }
                if key == changed || (changed == "late role" && key == "AXRole" && roles == 2) {
                    out = value
                    return status
                }
                if key == "AXChildren" { out = NSArray(); return .success }
                return ["AXRole", "AXIdentifier", "AXTitle", "AXDescription", "AXHelp", "AXEnabled"].contains(key)
                    ? .noValue : .attributeUnsupported
            }
        }
        precondition(inventory() == [1, 3])
        precondition(inventory("AXRole", value: "AXMenuItem" as NSString) == [1, 2, 3])
        for field in ["AXTitle", "AXDescription", "AXHelp", "AXValue", "AXIdentifier", "AXSubrole", "AXEnabled",
                      "AXMenuItemCmdChar", "AXMenuItemCmdModifiers", "AXMenuItemCmdGlyph", "AXMenuItemCmdVirtualKey",
                      "AXMenuItemMarkChar"] {
            precondition(inventory(field, value: "present" as NSString) == nil)
            precondition(inventory(field, status: .cannotComplete) == nil)
        }
        for status in [AXError.failure, .cannotComplete, .attributeUnsupported, .success] {
            precondition(inventory("AXRole", status: status) == nil)
            precondition(inventory("AXChildren", status: status) == nil)
        }
        precondition(inventory("AXChildren", status: .noValue) == nil)
        precondition(inventory("AXChildren", value: "not an inventory" as NSString) == nil)
        precondition(inventory("AXRole", status: .noValue, value: "AXMenu" as NSString) == nil)
        precondition(inventory("late role", value: "AXMenuItem" as NSString) == nil)
        precondition(inventory("AXMenuItemCmdChar", status: .noValue, value: "N" as NSString) == nil)
        precondition(LogicProbeIdentity.children(inventory: false) { _ in .failure } == nil)
    }

    static func embeddedMenuContentTests() {
        func project(_ leaf: String, fault: String = "", parent: String = "AXMenu") -> [Int]? {
            var leafReads = 0
            return LogicProbeIdentity.menuEntries([1, 2, 3], below: parent) { item, key, out in
                if key == "AXRole" {
                    let role = item == 2 ? "AXGroup" : (item == 4 ? leaf : "AXMenuItem")
                    if item == 4 { leafReads += 1 }
                    out = (item == 4 && leafReads > 1 && fault == "role change" ? "AXMenuItem" : role) as NSString
                    return .success
                }
                // No view title, identifier or value is needed to exclude a custom control.
                precondition(!["AXTitle", "AXValue", "AXIdentifier", "AXDescription", "AXHelp"].contains(key))
                if key == "AXChildren" {
                    if item == 2 || fault == "cycle" { out = NSArray(object: NSNumber(value: 4)) }
                    else if fault == "children" { return .failure }
                    else if fault == "unsupported" { return .attributeUnsupported }
                    else if fault == "empty" { return .noValue }
                    else if fault == "type" { out = "wrong type" as NSString }
                    else { out = NSArray() }
                    return .success
                }
                if item == 4 && key == "AXMenuItemCmdChar" {
                    if fault == "key" { out = "K" as NSString; return .success }
                    if fault == "key read" { return .cannotComplete }
                }
                return .attributeUnsupported
            }
        }
        precondition(project("AXTextField") == [1, 3])
        precondition(project("AXTextField", parent: "AXMenuItem") == nil)
        precondition(project("AXTextField", parent: "AXMenuBar") == nil)
        for role in ["?", "AX", "AXApplication", "AXSystemWide", "AXWindow", "AXSheet", "AXAlert", "AXDialog", "AXPopover",
                     "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"] {
            precondition(project(role) == nil)
        }
        for fault in ["children", "type", "cycle", "key", "key read", "unsupported", "empty", "role change"] {
            precondition(project("AXTextField", fault: fault) == nil)
        }
    }

    static func actionTests() {
        let project = URL(fileURLWithPath: "/tmp/Our Fixture.logicx", isDirectory: true)
        precondition(LogicProbeIdentity.matchesFixture(project.absoluteString, expected: project))
        precondition(LogicProbeIdentity.matchesFixture(project.path, expected: project))
        let local = "file://localhost/tmp/Our%20Fixture.logicx"
        precondition(LogicProbeIdentity.matchesFixture(local, expected: project))
        for authority in ["guest@localhost", "localhost:1234", "guest@"] {
            let document = "file://\(authority)/tmp/Our%20Fixture.logicx"
            precondition(!LogicProbeIdentity.matchesFixture(document, expected: project))
        }
        for wrong in [nil, "", "/tmp/Their Fixture.logicx", "file://other/tmp/Our%20Fixture.logicx",
                      project.path + ".old", project.absoluteString + "?other"] {
            precondition(!LogicProbeIdentity.matchesFixture(wrong, expected: project))
        }
        for error in [AXError.noValue, .attributeUnsupported, .cannotComplete] {
            precondition(LogicProbeIdentity.children(inventory: true) { _ in error } == nil)
        }
        precondition(LogicProbeIdentity.children(inventory: true) { value in
            value = NSArray()
            return .success
        }?.isEmpty == true)
        precondition(LogicProbeIdentity.children(inventory: false) { _ in .noValue }?.isEmpty == true)
        let display = "Mix [final]/AXSheet 100%2F"
        let encoded = "Mix %5Bfinal%5D%2FAXSheet 100%252F"
        precondition(LogicProbeIdentity.pathTitle(display) == "[\(encoded)]")
        precondition(LogicProbeIdentity.pathDetail(display, identifier: nil) == "[\(encoded)]")
        precondition(LogicProbeIdentity.pathDetail(nil, identifier: "field}/AX{") == "{field%7D%2FAX%7B}")
        precondition(LogicProbeIdentity.pathText("Project/Section…") == "Project/Section…")
        let chain = resolveMenuPath("AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[\(encoded)]",
                                    bar: 0, children: { [$0 + 1] },
                                    role: { [1: "AXMenuBarItem", 2: "AXMenu", 3: "AXMenuItem"][$0] ?? "" },
                                    title: { [1: "File", 3: display][$0] })
        precondition(chain == [1, 3])
        var popups = Set<Int>()
        let deferred = invokeMenu(pick: true, deferred: true, resolve: { chain }, same: ==,
            popups: { popups }, submenu: { $0 }, press: { popups.insert($0); return true },
            dismiss: { _ in false }, readyToAct: { true }, choose: { parent, pick in
                precondition(parent == 3 && pick && popups == [1, 3])
                popups.removeAll()
                return true
            }, wait: {})
        precondition(deferred == true)
        let path = "AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[Bounce]/AXMenu/AXMenuItem[Project/Section…]"
        func resolve(_ fault: String) -> [Int]? {
            resolveMenuPath(path, bar: 0, children: { node in
                switch node {
                case 0: return [1, 9]
                case 1: return [2]
                case 2: return fault == "duplicate parent" ? [3, 3] : [3, 6, 7, 8, 10]
                case 3: return [4]
                case 4: return fault == "duplicate leaf" ? [5, 5] : [5]
                default: preconditionFailure("visited an unrelated branch")
                }
            }, role: { node in
                if node == 1 || node == 9 { return "AXMenuBarItem" }
                return node == 2 || node == 4 ? "AXMenu" : "AXMenuItem"
            }, title: { node in
                if node == 5 && fault == "unreadable target" { return nil }
                return [1: "File", 3: "Bounce", 5: "Project/Section…", 9: "Window"][node]
            })
        }
        precondition(matchesMenuSelector(nil, expected: nil))
        precondition(matchesMenuSelector("globalMenuItemCall:", expected: "globalMenuItemCall:"))
        precondition(!matchesMenuSelector("showWindow:", expected: nil))
        precondition(!matchesMenuSelector(nil, expected: "globalMenuItemCall:"))
        precondition(!matchesMenuSelector("showWindow:", expected: "globalMenuItemCall:"))
        for blocked in ["makeKeyAndOrderFront:", "_openRecentDocument:"] {
            precondition(!matchesMenuSelector(blocked, expected: blocked))
        }
        precondition(resolve("four untitled siblings") == [1, 3, 5])
        for fault in ["duplicate parent", "duplicate leaf", "unreadable target"] {
            precondition(resolve(fault) == nil)
        }
        for fault in ["none", "changed", "unavailable", "press", "already open", "unreadable",
                      "no transition", "foreign popup", "stuck pick", "failed cancel", "replaced menu",
                      "replaced parent", "replaced before pick", "replaced before cleanup"] {
            var trace = [String]()
            var active: Set<Int> = fault == "already open" ? [7] : []
            let picked = invokeMenu(pick: fault != "press", resolve: {
                fault == "changed" && !trace.isEmpty ? [1, 5, 3] : [1, 2, 3]
            }, same: ==, popups: {
                fault == "unreadable" ? nil : active
            }, submenu: { n in
                if fault == "replaced menu" && active.contains(n) { return 9 }
                if fault == "replaced parent" && active.count == 2 && n == 1 { return 9 }
                if fault == "replaced before pick" && trace.last == "ready" && n == 2 { return 9 }
                if fault == "replaced before cleanup" && trace.last == "pick 3" && n == 1 { return 9 }
                return n
            }, press: { n in
                trace.append("open \(n)")
                if fault != "no transition" { active.insert(n) }
                if fault == "foreign popup" { active.insert(7) }
                return true
            }, dismiss: { n in
                trace.append("dismiss \(n)")
                if fault != "failed cancel" { active.remove(n) }
                return true
            }, readyToAct: {
                if fault == "replaced before pick" && trace.last == "open 2" { trace.append("ready") }
                return true
            }, choose: { n, pick in
                guard fault != "unavailable" else { return false }
                trace.append(pick ? "pick \(n)" : "press \(n)")
                if fault == "none" { active.removeAll() }
                return true
            }, wait: {})
            switch fault {
            case "none": precondition(picked == true && trace == ["open 1", "open 2", "pick 3"])
            case "press": precondition(picked == true && trace == ["press 3"])
            case "changed": precondition(picked == false && trace == ["open 1", "dismiss 1"])
            case "unavailable": precondition(picked == false && trace == ["open 1", "open 2", "dismiss 2", "dismiss 1"])
            case "already open", "unreadable": precondition(picked == nil && trace.isEmpty)
            case "no transition": precondition(picked == false && trace == ["open 1"])
            case "foreign popup": precondition(picked == nil && trace == ["open 1"])
            case "stuck pick": precondition(picked == false && active.isEmpty && trace.suffix(2) == ["dismiss 2", "dismiss 1"])
            case "failed cancel": precondition(picked == nil && trace.last == "dismiss 2")
            case "replaced menu": precondition(picked == nil && trace == ["open 1"], "\(trace)")
            case "replaced parent": precondition(picked == nil && trace == ["open 1", "open 2"])
            case "replaced before pick": precondition(picked == nil && trace == ["open 1", "open 2", "ready"])
            default: precondition(picked == nil && trace == ["open 1", "open 2", "pick 3"])
            }
        }
        for pick in [false, true] {
            for replacement: [Int]? in [nil, [1, 2, 4], [1, 4, 3]] {
                var active = Set<Int>()
                var resolved = false, changed = false, chosen = false
                var dismissed = [Int]()
                let result = invokeMenu(pick: pick, resolve: {
                    resolved = true
                    return changed ? replacement : [1, 2, 3]
                }, same: ==, popups: {
                    // The command changes after path resolution, while checking the popup set.
                    if resolved && active.count == (pick ? 2 : 0) { changed = true }
                    return active
                }, submenu: { $0 }, press: { active.insert($0); return true },
                dismiss: { dismissed.append($0); active.remove($0); return true },
                readyToAct: { true }, choose: { _, _ in chosen = true; return true }, wait: {})
                precondition(changed && !chosen && result == false)
                precondition(dismissed == (pick ? [2, 1] : []) && active.isEmpty)
            }
        }
        // Foreground inspection can take long enough for the parent menu to change.
        var staleActions = [String]()
        for stage in ["open", "cleanup"] {
            var active = Set<Int>(), replaced = false, attempted = false
            let result = invokeMenu(pick: true, resolve: { [1, 2, 3] }, same: ==,
                popups: { active }, submenu: { replaced && $0 == 1 ? 9 : $0 },
                press: { item in
                    if stage == "open" && item == 2 { staleActions.append(stage) }
                    active.insert(item)
                    return true
                }, dismiss: { item in
                    if stage == "cleanup" { staleActions.append(stage) }
                    active.remove(item)
                    return true
                }, readyToAct: {
                    if (stage == "open" && active == [1]) || (stage == "cleanup" && attempted) {
                        replaced = true
                    }
                    return true
                }, choose: { _, _ in attempted = true; return false }, wait: {})
            if !replaced || result != nil { staleActions.append("missed " + stage) }
        }
        precondition(staleActions.isEmpty, "Stale menu actions: \(staleActions)")
        // Only a shrinking prefix of the original menus can be settling after a pick.
        // An intervening popup cannot become ours by disappearing or reusing a number.
        var unsafeTransitions = [String]()
        for (name, frames) in [
            ("foreign", [[1, 2, 7], []]), ("orphan", [[2], []]),
            ("reopened", [[1], [1, 2], []]), ("replaced", [[1, 2], []]),
            ("ordered", [[1, 2], [1], []]), ("together", [[]]),
        ] {
            var active = Set<Int>(), selected = false, dismissed = false, frame = 0
            let result = invokeMenu(pick: true, resolve: { [1, 2, 3] }, same: ==,
                popups: { active }, submenu: { item in
                    selected && name == "replaced" && item == 1 ? 9 : item
                }, press: { active.insert($0); return true },
                dismiss: { _ in dismissed = true; return true }, readyToAct: { true },
                choose: { _, _ in selected = true; return true }, wait: {
                    if selected && frame < frames.count {
                        active = Set(frames[frame])
                        frame += 1
                    }
                })
            let valid = name == "ordered" || name == "together"
            if !selected || dismissed || result != (valid ? true : nil) { unsafeTransitions.append(name) }
        }
        precondition(unsafeTransitions.isEmpty, "Unexpected menu transitions: \(unsafeTransitions)")
        func button(_ id: String?, cancel: Int? = nil, close: Int? = nil, owned: Bool = true,
                    commit: Int? = nil) -> Int? {
            dismissal(identifier: id, same: ==, cancel: { cancel }, named: { 2 }, close: { close },
                      matchesDefault: { $0 == commit }, owned: { _ in owned }, permitted: { _ in true })?.0
        }
        precondition(button("other") == nil)
        precondition(button("open-panel") == 2)
        precondition(button("save-panel", cancel: 1) == nil)
        precondition(button("save-panel", cancel: 2) == 2)
        // Save, MIDI Import and audio Export can all expose a New Folder
        // button (11) beside Cancel (22) and the default commit button (33).
        for (panel, action) in [("save-panel", "Save"), ("open-panel", "Import"), ("open-panel", "Export")] {
            func attempt(_ first: Int?, _ second: Int?, _ named: Int?, succeeds: Bool = false) {
                var checked = false
                var presses: [Int] = []
                func resolve() -> (Int, String)? {
                    dismissal(identifier: panel, same: ==, cancel: { checked ? second : first },
                              named: { named }, close: { 11 }, matchesDefault: { $0 == 33 },
                              owned: { _ in true }, permitted: { _ in true })
                }
                let how = pressDismissal(resolve: resolve, stillMatched: {
                    checked = true
                    return true
                }, stillPresent: { true }, same: ==, press: { button in
                    presses.append(button)
                    return true
                })
                precondition((how != nil) == succeeds && presses == (succeeds ? [22] : []), action)
            }
            attempt(11, 11, 22)
            attempt(22, 11, 22)
            attempt(22, nil, 22)
            attempt(nil, 11, 22)
            attempt(11, 11, nil)
            attempt(22, 22, nil)
            attempt(22, 22, 22, succeeds: true)
            attempt(nil, nil, 22, succeeds: true)
        }
        precondition(button("other", close: 3) == 3)
        precondition(button("open-panel", owned: false) == nil)
        precondition(button("save-panel", commit: 2) == nil)
        precondition(button(nil, cancel: 1, close: 3, commit: 1) == nil)
    }

    static func surfaceTests() throws {
        let json = """
        {"role":"AXWindow","subrole":"AXDialog","title":"저장","identifier":"save-panel",
         "control":{"role":"AXTextField","identifier":"saveAsNameTextField"}}
        """
        let expected = try JSONDecoder().decode(SurfaceIdentity.self, from: Data(json.utf8))
        func root(_ handle: Int, _ subrole: String, _ title: String, _ id: String? = nil,
                  role: String = "AXWindow") -> Surface<Int> {
            Surface(element: handle, root: Row(surface: "project.lifecycle", path: "\(role)[\(title)]", role: role,
                subrole: subrole, title: title, description: nil, help: nil, value: nil, identifier: id, enabled: nil))
        }
        let main = root(1, "AXStandardWindow", "fixture")
        let save = root(2, "AXDialog", "저장", "save-panel")
        let other = root(3, "AXDialog", "저장", "save-panel")
        let alert = root(4, "AXSystemDialog", "저장", "save-panel")
        let sheet = root(5, "", "extra", role: "AXSheet")
        let field = Row(surface: "project.lifecycle", path: "AXWindow[저장]/AXTextField", role: "AXTextField",
                        subrole: nil, title: nil, description: nil, help: nil, value: nil, identifier: "saveAsNameTextField",
                        enabled: true)
        let cancel = Row(surface: "project.lifecycle", path: "AXWindow[저장]/AXButton", role: "AXButton",
                         subrole: nil, title: nil, description: nil, help: nil, value: nil, identifier: "CancelButton",
                         enabled: true)
        func run(_ during: [Surface<Int>], before: [Surface<Int>] = [main], after: [Surface<Int>] = [main],
                 descendants: [Row] = [field, cancel], recheck: [Surface<Int>]? = nil, last: [Surface<Int>]? = nil,
                 changeControls: Bool = false, opened: Bool = true, closed: [Int] = [], accepted: Bool = false) {
            var snapshots = [before, during, recheck ?? during, during, last ?? during, during]
            var actions: [Int] = []
            var presses = 0, reads = 0
            let result = navigate(expecting: expected, same: ==, surfaces: {
                actions.isEmpty ? (snapshots.isEmpty ? during : snapshots.removeFirst()) : after
            }, open: {
                presses += 1
                return true
            }, read: { target in
                reads += 1
                return [target.root] + (changeControls && reads == 3 ? [] : descendants)
            }, close: { window, valid, _ in
                guard valid() else { return nil }
                actions.append(window.element)
                return "CancelButton(AXWindow)"
            }, wait: { _ in })
            precondition(presses == (opened ? 1 : 0))
            precondition(actions == closed && result.opened == accepted)
            precondition(result.census == (accepted ? [save.root, field, cancel] : []))
            precondition(result.restored == accepted)
        }
        run([main, alert])
        run([main, save, sheet])
        run([main, save], before: [main, alert], opened: false)
        run([main, save], before: [], opened: false)
        run([main, save], changeControls: true)
        run([main, save], descendants: [])
        run([main, save], descendants: [field])
        run([main, save], descendants: [field, cancel, cancel])
        run([main, save], descendants: [field, field, cancel])
        run([main, save], descendants: [field, sheet.root, cancel])
        run([main, root(6, "AXDialog", "Save", "save-panel")])
        run([main, root(7, "AXDialog", "저장", "open-panel")])
        run([main, save], recheck: [main, other])
        run([main, save], last: [main, save, sheet])
        run([main, save], after: [root(8, "AXStandardWindow", "fixture")], closed: [2])
        run([save, main], closed: [2], accepted: true)

        // A broken sibling supplies neither a row nor an action. Its healthy
        // siblings still establish the identity and the named cancellation.
        var actions = DismissalEvidence<Int>(expected)
        let partial = readSurface(save, depth: 1, role: { $0 == 3 ? "AXTextField" : "AXButton" },
            children: { $0 == 2 ? [3, 4, 5] : [] },
            identifier: { .readable($0 == 3 ? "saveAsNameTextField" : "CancelButton") },
            attr: { _, key in key == "AXEnabled" ? kCFBooleanTrue : nil },
            hasGap: { $0 == 4 }, actions: &actions)
        precondition(partial?.count == 3 && expected.accepts(partial ?? []))
        precondition(!actions.permits(4, same: ==) && actions.permits(5, same: ==))

        for replaced in [false, true] {
            var visible = false, attempted = false, failedRead = false
            let recovered = navigate(expecting: expected, same: ==, surfaces: {
                visible ? [main, replaced && failedRead ? other : save] : [main]
            }, open: { visible = true; return true }, read: { _ in
                failedRead = true
                return nil
            }, close: { _, _, _ in preconditionFailure() }, cleanup: { window, retained in
                precondition(window.element == save.element && retained())
                attempted = true
                visible = false
                return "CancelButton(AXWindow)"
            }, wait: { _ in })
            precondition(attempted == !replaced && recovered.restored == !replaced)
            precondition(!recovered.opened && recovered.census.isEmpty && recovered.error != nil)
            precondition(recovered.closed_by == (replaced ? [] : ["CancelButton(AXWindow)"]))
        }
    }

    static func traversalIdentifiers() {
        func wrapped(_ status: AXError) -> AXValue {
            var error = status
            return AXValueCreate(.axError, &error)!
        }
        func retry(_ items: [AnyObject]?, _ status: AXError = .success) -> TraversalIdentifier? {
            TraversalIdentifier.read(scalar: { _ in .failure }, batch: {
                $0 = items.map { $0 as CFArray }
                return status
            })
        }
        let failure = wrapped(.failure)
        precondition(retry([failure]) == .traverseOnly)
        precondition(retry([failure], .failure) == nil)
        precondition(retry(nil) == nil && retry([]) == nil && retry([failure, failure]) == nil)
        precondition(retry(["_NS:731" as NSString]) == nil && retry([NSNull()]) == nil)
        var point = CGPoint.zero
        precondition(retry([AXValueCreate(.cgPoint, &point)!]) == nil)
        for status in [AXError.noValue, .attributeUnsupported, .invalidUIElement, .cannotComplete, .success] {
            precondition(retry([wrapped(status)]) == nil)
        }
        func direct(_ status: AXError, _ payload: CFTypeRef? = nil) -> TraversalIdentifier? {
            TraversalIdentifier.read(scalar: { $0 = payload; return status },
                                     batch: { _ in preconditionFailure("unexpected retry") })
        }
        precondition(direct(.noValue) == .readable(nil) && direct(.attributeUnsupported) == .readable(nil))
        precondition(direct(.success, "_NS:731" as NSString) == .readable("_NS:731"))
        precondition(direct(.failure, failure) == nil && direct(.cannotComplete) == nil)
        precondition(direct(.success, failure) == nil && direct(.success) == nil)
    }

    static func italianBounce() throws {
        let json = """
        {"role":"AXWindow","subrole":"AXDialog","identifier":"_NS:1217",
         "control":{"role":"AXCheckBox","identifier":"_NS:731","title":"Aggiungi al progetto"},
         "witnesses":[{"role":"AXTable","identifier":"_NS:472"},{"role":"AXPopUpButton","identifier":"_NS:894"}],
         "cancel":{"role":"AXButton","identifier":"_NS:315"}}
        """
        let identity = try JSONDecoder().decode(SurfaceIdentity.self, from: Data(json.utf8))
        func window(_ handle: Int, _ subrole: String, _ id: String?, role: String = "AXWindow") -> Surface<Int> {
            Surface(element: handle, root: Row(surface: "project.export", path: role, role: role,
                subrole: subrole, title: nil, description: nil, help: nil, value: nil, identifier: id, enabled: nil))
        }
        let project = window(-1, "AXStandardWindow", nil)
        let dialog = window(0, "AXDialog", "_NS:1217")
        // Preorder up to the failing read. The sixth direct child (20) failed after
        // all four controls. Also inject the failure on their enclosing group (5).
        let roles = ["AXWindow", "AXScrollArea", "AXTable", "AXButton", "AXButton", "AXGroup",
                     "AXCheckBox", "AXStaticText", "AXStaticText", "AXPopUpButton", "AXCheckBox",
                     "AXCheckBox", "AXStaticText", "AXPopUpButton", "AXStaticText", "AXPopUpButton",
                     "AXStaticText", "AXPopUpButton", "AXPopUpButton", "AXStaticText", "AXGroup"]
        let children = [0: [1, 3, 4, 5, 19, 20], 1: [2], 5: Array(6...18)]
        let ids = [2: "_NS:472", 3: "_NS:315", 9: "_NS:894", 10: "_NS:731"]
        let titles = [3: "Annulla", 5: "Parent", 10: "Aggiungi al progetto", 20: "Sibling"]

        enum ReadFailure: Equatable { case role(Int), children(Int) }
        func run(_ expected: SurfaceIdentity, unreadable: Int, from first: Int = 1,
                 failure: ReadFailure? = nil, sheetDuringResolve: Bool = false, accepted: Bool) {
            var evidence = DismissalEvidence<Int>(expected)
            var visible = false, reads = 0, resolutions = 0
            var pressed = [Int]()
            var failedRead: ReadFailure?
            func role(_ node: Int) -> String {
                if failure == .role(node) {
                    failedRead = .role(node)
                    return "?"
                }
                return roles[node]
            }
            func subtree(_ node: Int) -> [Int]? {
                precondition(failedRead == nil, "traversed past a failed read")
                precondition(node != 2, "never descend into a table")
                if failure == .children(node) {
                    failedRead = .children(node)
                    return nil
                }
                return children[node] ?? []
            }
            func identifier(_ node: Int) -> TraversalIdentifier? {
                precondition(failedRead == nil, "looked for an identifier after a failed read")
                guard node == unreadable && reads >= first else { return .readable(ids[node]) }
                return TraversalIdentifier.read(scalar: { _ in .failure }, batch: { values in
                    var code = AXError.failure
                    values = [AXValueCreate(.axError, &code)!] as CFArray
                    return .success
                })
            }
            func attr(_ node: Int, _ key: String) -> CFTypeRef? {
                if key == "AXTitle" { return titles[node] as NSString? }
                if key == "AXEnabled" { return kCFBooleanTrue }
                precondition(key != "AXIdentifier", "do not read an identifier again to form the path")
                return nil
            }
            func read(_ surface: Surface<Int>) -> [Row]? {
                reads += 1
                let rows = readSurface(surface, depth: 6, role: role, children: subtree,
                                       identifier: identifier, attr: attr, actions: &evidence)
                if let failure {
                    precondition(failedRead == failure, "missed the injected failure")
                    precondition(rows == nil, "the walker returned a partial census after a failed \(failure) read")
                }
                return rows
            }
            func resolve() -> (Int, String)? {
                resolutions += 1
                return dismissal(identifier: dialog.root.identifier, same: ==, cancel: { 3 }, named: { nil },
                          close: { nil }, matchesDefault: { $0 == 4 }, owned: { $0 == 3 },
                          permitted: { evidence.permits($0, same: ==) })
            }
            func close(_ target: Surface<Int>, _ recheck: () -> Bool, _ present: () -> Bool) -> String? {
                precondition(target.element == dialog.element)
                return pressDismissal(resolve: resolve, stillMatched: recheck, stillPresent: present,
                                      same: ==, press: { button in
                    pressed.append(button)
                    visible = false
                    return true
                })
            }
            let result = navigate(expecting: expected, same: ==, surfaces: {
                guard visible else { return [project] }
                if sheetDuringResolve && resolutions == 2 {
                    return [dialog, project, window(99, "", nil, role: "AXSheet")]
                }
                return [dialog, project]
            }, open: { visible = true; return true }, read: read, close: close, wait: { _ in })
            precondition(!sheetDuringResolve || (resolutions == 2 && pressed.isEmpty),
                         "Unexpected sheet during final Cancel resolution")
            precondition(reads >= first && result.opened == accepted && result.restored == accepted)
            precondition(pressed == (accepted ? [3] : []) && visible != accepted)
            if accepted {
                precondition(result.closed_by == ["AXCancelButton"])
                precondition(result.census.contains { $0.title == "Annulla" && $0.identifier == "_NS:315" })
                precondition(result.census.contains { $0.identifier == "_NS:731" && $0.path.contains("/AXGroup/AXCheckBox") })
                precondition(!result.census.contains { $0.title == titles[unreadable] })
            } else {
                precondition(result.census.isEmpty && result.closed_by.isEmpty)
            }
        }
        run(identity, unreadable: 20, accepted: true)
        run(identity, unreadable: 20, sheetDuringResolve: true, accepted: false)
        run(identity, unreadable: 5, accepted: true)
        run(identity, unreadable: 5, failure: .children(5), accepted: false)
        // Fail on a sibling after all the witnesses. Dropping that subtree would
        // still satisfy the dialog identity, so the walker itself must refuse.
        run(identity, unreadable: 20, failure: .role(20), accepted: false)
        run(identity, unreadable: 20, failure: .children(20), accepted: false)
        run(identity, unreadable: 5, failure: .children(20), accepted: false)
        for target in [2, 3, 9, 10] { run(identity, unreadable: target, accepted: false) }
        run(identity, unreadable: 10, from: 3, accepted: false)

        // No required ID or named cancel in this plan. The title still cannot
        // rescue an unreadable witness, nor can AXCancelButton rescue that handle.
        let byTitle = """
        {"role":"AXWindow","subrole":"AXDialog","identifier":"_NS:1217",
         "control":{"role":"AXCheckBox","title":"Aggiungi al progetto"}}
        """
        let unnamed = try JSONDecoder().decode(SurfaceIdentity.self, from: Data(byTitle.utf8))
        run(unnamed, unreadable: 5, accepted: true)
        run(unnamed, unreadable: 10, accepted: false)
        run(unnamed, unreadable: 3, accepted: false)
    }

    static func lookalikes() throws {
        func row(_ role: String, _ title: String, _ id: String? = nil, value: String? = nil,
                 document: Bool? = nil, subrole: String = "AXDialog") -> Row {
            Row(surface: "x", path: role == "AXWindow" ? role : "AXWindow/" + role, role: role,
                subrole: subrole, title: title, description: nil, help: nil, value: value, identifier: id,
                enabled: true, fixtureDocument: document)
        }
        let main = Surface(element: 1, root: row("AXWindow", "fixture", subrole: "AXStandardWindow"))
        func check(_ json: String, _ rows: [Row], accepts: Bool = false, lateSheet: Bool = false) throws {
            let expected = try JSONDecoder().decode(SurfaceIdentity.self, from: Data(json.utf8))
            let candidate = Surface(element: 2, root: rows[0])
            var appeared = false, dismissals = 0
            var closing = false, sheetVisible = false
            let result = navigate(expecting: expected, same: ==, surfaces: {
                guard appeared && dismissals == 0 else { return [main] }
                if sheetVisible { return [main, candidate, Surface(element: 3, root: row("AXSheet", "Unexpected"))] }
                return [main, candidate]
            }, open: { appeared = true; return true }, read: { _ in
                if closing && lateSheet { sheetVisible = true }
                return rows
            }, close: { _, valid, _ in
                closing = true
                guard valid() else { return nil }
                dismissals += 1
                return "AXCancelButton(AXWindow)"
            }, wait: { _ in })
            precondition(!lateSheet || (sheetVisible && dismissals == 0), "Sheet appeared during final control read")
            precondition(dismissals == (accepts ? 1 : 0) && result.census == (accepts ? rows : []))
            precondition(result.opened == accepts && result.restored == accepts)
        }
        for (index, action) in ["Create", "Import", "Export"].enumerated() {
            let identifier = index == 0 ? "_NS:622" : "OKButton"
            let description = """
            {"role":"AXWindow","subrole":"AXDialog","title":"Fixture",
             "control":{"role":"AXButton","title":"\(action)"}}
            """
            let identity = try JSONDecoder().decode(SurfaceIdentity.self, from: Data(description.utf8))
            var gate = DismissalEvidence<Int>(identity)
            let witness = 100 + index
            gate.observe(witness, row: row("AXButton", action, identifier))
            var presses = 0
            for method in ["cancel", "close", "named"] {
                let pick = dismissal(identifier: method == "named" ? "open-panel" : "other", same: ==,
                                     cancel: { method == "cancel" ? witness : nil },
                                     named: { witness }, close: { witness },
                                     matchesDefault: { _ in false }, owned: { _ in true },
                                     permitted: { gate.permits($0, same: ==) })
                if pick != nil { presses += 1 }
            }
            precondition(presses == 0 && gate.permits(42, same: ==))
        }
        let pair = """
        {"role":"AXWindow","subrole":"AXDialog","title":"Fixture",
         "control":{"role":"AXButton","identifier":"_NS:73"},"cancel":{"role":"AXButton","identifier":"_NS:64"}}
        """
        var gate = DismissalEvidence<Int>(try JSONDecoder().decode(SurfaceIdentity.self, from: Data(pair.utf8)))
        precondition(!gate.permits(1, same: ==))
        gate.observe(1, row: row("AXButton", "Cancel", "_NS:64"))
        gate.observe(2, row: row("AXButton", "OK", "_NS:73"))
        precondition(gate.permits(1, same: ==) && !gate.permits(2, same: ==) && !gate.permits(3, same: ==))
        gate.observe(3, row: row("AXButton", "Cancel", "_NS:64"))
        precondition(!gate.permits(1, same: ==) && !gate.permits(3, same: ==))
        let export = """
        {"role":"AXWindow","subrole":"AXDialog","identifier":"open-panel","stem_options":true,
         "control":{"role":"AXButton","identifier":"OKButton","title":"Export"},
         "witnesses":[{"role":"AXPopUpButton","identifier":"_NS:317"},{"role":"AXPopUpButton","identifier":"where popup"}]}
        """
        let shared = [row("AXWindow", "Open", "open-panel"), row("AXButton", "Export", "OKButton"),
                      row("AXButton", "Cancel", "CancelButton"),
                      row("AXPopUpButton", "Where", "where popup", value: "One File per Track")]
        let options = ["_NS:317", "other1", "other2", "other3", "other4"].map { row("AXPopUpButton", "", $0) }
        try check(export, shared)
        try check(export, shared + options, accepts: true)
        try check(export, shared + options, lateSheet: true)
        try check(export, shared + options.dropFirst() + [row("AXPopUpButton", "", "unknown")])
        let keyboard = """
        {"role":"AXWindow","subrole":"AXDialog","title_suffix":"Keyboard","control":{"role":"AXCheckBox","identifier":"toggle"}}
        """
        let toggle = row("AXCheckBox", "", "toggle")
        let project = LogicProbeIdentity.fixture.deletingPathExtension().lastPathComponent
        try check(keyboard, [row("AXWindow", "Other - Keyboard"), toggle])
        try check(keyboard, [row("AXWindow", project + " - Keyboard", document: false), toggle])
        try check(keyboard, [row("AXWindow", project + " - Keyboard", document: true), toggle], accepts: true)
        let plan = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "nav-plan.json")))
        let steps = (plan as! [String: Any])["steps"] as! [[String: Any]]
        for id in ["go_to_position", "control_surface_setup"] {
            guard let step = steps.first(where: { $0["id"] as? String == id }),
                  let signature = step["identity"] as? [String: Any] else { preconditionFailure() }
            let fixture = row("AXWindow", signature["title"] as! String, signature["identifier"] as? String,
                              subrole: signature["subrole"] as! String)
            let json = try JSONSerialization.data(withJSONObject: signature)
            try check(String(decoding: json, as: UTF8.self), [fixture])
        }
    }

    static func replacedExecutable() throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        let selfURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let bundle = scratch.appendingPathComponent("Fixture.app")
        let contents = bundle.appendingPathComponent("Contents")
        let bin = contents.appendingPathComponent("MacOS")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "fixture", "CFBundleIdentifier": "com.apple.logic10",
                    "CFBundleVersion": "42", "CFBundleShortVersionString": "1"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let image = bin.appendingPathComponent("fixture")
        let next = scratch.appendingPathComponent("replacement")
        try files.copyItem(at: selfURL, to: image)
        try files.copyItem(at: selfURL, to: next)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        for entry in [image, next] {
            try files.setAttributes([.modificationDate: stamp], ofItemAtPath: entry.path)
        }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = image
        child.arguments = ["--child"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer {
            input.fileHandleForWriting.closeFile()
            child.waitUntilExit()
            precondition(child.terminationStatus == 0)
        }
        precondition(output.fileHandleForReading.readData(ofLength: 1) == Data([1]))
        let pid = child.processIdentifier
        func checkBoth(_ expected: Int32) throws {
            precondition(CommandLine.arguments.count == 3)
            for program in CommandLine.arguments.dropFirst() {
                let check = Process(), output = Pipe()
                check.executableURL = URL(fileURLWithPath: program)
                check.arguments = [bundle.path, String(pid)]
                check.standardOutput = output
                check.standardError = FileHandle.nullDevice
                try check.run()
                check.waitUntilExit()
                precondition(check.terminationStatus == expected)
                precondition(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
            }
        }
        try checkBoth(0)
        precondition(LogicProbeIdentity.mappedImage(pid: pid, executable: image) != nil)
        precondition(LogicProbeIdentity.mappedImage(pid: pid, executable: next) == nil)
        precondition(rename(next.path, image.path) == 0)
        let date = try image.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        precondition(date == stamp)
        for _ in 0..<2 {
            precondition(child.isRunning)
            try checkBoth(2)
            precondition(LogicProbeIdentity.mappedImage(pid: pid, executable: image) == nil)
        }
    }
}
