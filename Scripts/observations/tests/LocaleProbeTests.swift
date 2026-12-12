// macOS-only. The child is a copy of this fixture. Neither process opens Logic or uses AX.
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
        try surfaceTests()
        print("Checked surface identity, close ownership and baseline restoration.")
        try replacedExecutable()
        print("The loaded executable survived a path replacement and the probe rejected it.")
    }


    static func actionTests() {
        let project = URL(fileURLWithPath: "/tmp/Our Fixture.logicx", isDirectory: true)
        precondition(LogicProbeIdentity.matchesFixture(project.absoluteString, expected: project))
        precondition(LogicProbeIdentity.matchesFixture(project.path, expected: project))
        for wrong in [nil, "", "/tmp/Their Fixture.logicx", "file://other/tmp/Our%20Fixture.logicx",
                      project.path + ".old", project.absoluteString + "?other"] {
            precondition(!LogicProbeIdentity.matchesFixture(wrong, expected: project))
        }
        for fault in ["none", "changed", "unavailable", "press"] {
            var trace = [String]()
            let picked = invokeMenu(pick: fault != "press", resolve: {
                fault == "changed" && !trace.isEmpty ? [1, 5, 3] : [1, 2, 3]
            }, same: ==, begin: { n in
                trace.append("open \(n)")
                return n
            }, dismiss: { trace.append("dismiss \($0)") }, choose: { n, pick in
                guard fault != "unavailable" else { return false }
                trace.append(pick ? "pick \(n)" : "press \(n)")
                return true
            })
            switch fault {
            case "none": precondition(picked && trace == ["open 1", "open 2", "pick 3"])
            case "changed": precondition(!picked && trace == ["open 1", "dismiss 1"])
            case "press": precondition(picked && trace == ["press 3"])
            default: precondition(!picked && trace == ["open 1", "open 2", "dismiss 2", "dismiss 1"])
            }
        }
        func button(_ id: String?, cancel: Int? = nil, close: Int? = nil, owned: Bool = true,
                    commit: Int? = nil) -> Int? {
            dismissal(identifier: id, cancel: { cancel }, named: { 2 }, close: { close },
                      matchesDefault: { $0 == commit }, owned: { _ in owned })?.0
        }
        precondition(button("other") == nil)
        precondition(button("open-panel") == 2)
        precondition(button("save-panel", cancel: 1) == 1)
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
        func run(_ during: [Surface<Int>], before: [Surface<Int>] = [main], after: [Surface<Int>] = [main],
                 descendants: [Row] = [field], recheck: [Surface<Int>]? = nil, last: [Surface<Int>]? = nil,
                 changeControls: Bool = false, opened: Bool = true, closed: [Int] = [], accepted: Bool = false) {
            var snapshots = [before, during, recheck ?? during, last ?? during, after]
            var actions: [Int] = []
            var presses = 0, reads = 0
            let result = navigate(expecting: expected, same: ==, surfaces: {
                snapshots.isEmpty ? after : snapshots.removeFirst()
            }, open: {
                presses += 1
                return true
            }, read: { target in
                reads += 1
                return [target.root] + (changeControls && reads == 3 ? [] : descendants)
            }, close: { window, valid in
                guard valid() else { return nil }
                actions.append(window.element)
                return "CancelButton(AXWindow)"
            }, wait: { _ in })
            precondition(presses == (opened ? 1 : 0))
            precondition(actions == closed && result.opened == accepted)
            precondition(result.census == (accepted ? [save.root, field] : []))
            precondition(result.restored == accepted)
        }
        run([main, alert])
        run([main, save, sheet])
        run([main, save], before: [main, alert], opened: false)
        run([main, save], before: [], opened: false)
        run([main, save], changeControls: true)
        run([main, save], descendants: [])
        run([main, save], descendants: [field, field])
        run([main, save], descendants: [field, sheet.root])
        run([main, root(6, "AXDialog", "Save", "save-panel")])
        run([main, root(7, "AXDialog", "저장", "open-panel")])
        run([main, save], recheck: [main, other])
        run([main, save], last: [main, save, sheet])
        run([main, save], after: [root(8, "AXStandardWindow", "fixture")], closed: [2])
        run([save, main], closed: [2], accepted: true)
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
