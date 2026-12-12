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
        try surfaceTests()
        print("Checked surface identity, close ownership and baseline restoration.")
        try replacedExecutable()
        print("The loaded executable survived a path replacement and the probe rejected it.")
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
                 opened: Bool = true, closed: [Int] = [], accepted: Bool = false) {
            var snapshots = [before, during, recheck ?? during, last ?? during, after]
            var actions: [Int] = []
            var presses = 0
            let result = navigate(expecting: expected, same: ==, surfaces: {
                snapshots.isEmpty ? after : snapshots.removeFirst()
            }, open: {
                presses += 1
                return true
            }, read: { [$0.root] + descendants }, close: { window, valid in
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
        let image = scratch.appendingPathComponent("fixture")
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
        precondition(LogicProbeIdentity.mappedImage(pid: pid, executable: image) != nil)
        precondition(LogicProbeIdentity.mappedImage(pid: pid, executable: next) == nil)
        precondition(rename(next.path, image.path) == 0)
        let date = try image.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        precondition(date == stamp)
        for _ in 0..<2 {
            precondition(child.isRunning)
            precondition(LogicProbeIdentity.mappedImage(pid: pid, executable: image) == nil)
        }
    }
}
