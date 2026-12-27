import ApplicationServices
import CryptoKit
import Darwin
import Foundation

/// The surfaces a plug-in parameter can be written on, best first.
///
/// Logic's OSC surface names the selected track, its inserts, the plug-in in focus and each parameter, and
/// answers every write with its own text, on any track of the project. Mackie is explicit-only (#862). Its bounded Channel EQ
/// write needs a fresh bank walk, a Select probe and independent Mixer and editor reads on each call.
enum PluginParameterProvider: Int, Codable, Comparable, Sendable {
    case oscSurface = 0
    case controlsViewAX = 1
    case separateAUInstance = 2
    case pixelGUI = 3

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var canHostVerifiedWrite: Bool {
        self == .oscSurface || self == .controlsViewAX
    }
}

func preferredHostPlane(
    available: Set<PluginParameterProvider>
) -> PluginParameterProvider? {
    available.filter(\.canHostVerifiedWrite).min()
}

/// #306. The two observed Mix settings are the entire supported domain.
/// Approval is scoped to this image and this compound Controls row. Never
/// promote the caller's generic read manifest or derive authority from it.
enum RaumMix {
    static let build = "sha256:3b892e9f7376b81564bff6ec2360a20a9911303a3e318727586f6071d870fe15"

    static func matches(info: [String: Any], digest: String) -> Bool {
        guard digest == build,
              info["CFBundleIdentifier"] as? String == "com.native-instruments.Raum.component",
              info["CFBundleVersion"] as? String == "1.3.7",
              let units = info["AudioComponents"] as? [[String: Any]], units.count == 1,
              let unit = units.first else { return false }
        return unit["type"] as? String == "aufx" && unit["manufacturer"] as? String == "-NI-"
            && unit["subtype"] as? String == "Ni$Q" && unit["version"] as? Int == 66311
    }

    // A process-wide census cannot identify an insert. Require the actual
    // Controls receiver and table to belong to the same remote AU host.
    static func host(of window: AXUIElement, table: AXUIElement, slider: AXUIElement) -> pid_t? {
        var logic: pid_t = 0, owner: pid_t = 0, tableOwner: pid_t = 0
        guard AXUIElementGetPid(window, &logic) == .success, logic > 0,
              AXUIElementGetPid(slider, &owner) == .success, owner > 0, owner != logic,
              AXUIElementGetPid(table, &tableOwner) == .success, tableOwner == owner,
              TCCResponsibility.responsiblePID(for: owner) == logic,
              let path = TCCResponsibility.executablePath(of: owner),
              path.hasPrefix("/System/Library/"), path.contains("/AUHostingService") else { return nil }
        let contents = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/Components/Raum.component/Contents")
        let image = contents.appendingPathComponent("MacOS/Raum")
        var file = stat()
        guard stat(image.path, &file) == 0,
              let plist = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let bytes = try? Data(contentsOf: image, options: .mappedIfSafe),
              matches(info: info, digest: "sha256:" + SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined())
        else { return nil }

        var final = stat()
        guard mapsExecutable(pid: owner, file: file), stat(image.path, &final) == 0,
              file.st_dev == final.st_dev, file.st_ino == final.st_ino,
              file.st_ctimespec.tv_sec == final.st_ctimespec.tv_sec,
              file.st_ctimespec.tv_nsec == final.st_ctimespec.tv_nsec else { return nil }
        return owner
    }

    // File handles alone include scanners. Match the executable mapping's
    // device and inode, including when an update replaced the file in place.
    private static func mapsExecutable(pid: pid_t, file: stat) -> Bool {
        var address: UInt64 = 0
        var region = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        var found = false
        for _ in 0..<65536 {
            guard AccessibilityChannel.pluginOperationIsCurrent() else { return false }
            errno = 0
            let length = proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size)
            // Only end-of-map can complete a census. A partial read, permission
            // failure or scan limit cannot rule out a second loaded component.
            if length == 0 { return found && errno == EINVAL }
            guard length == size else { return false }
            let info = region.prp_prinfo
            let vnode = region.prp_vip.vip_vi.vi_stat
            if info.pri_protection & UInt32(VM_PROT_EXECUTE) != 0, vnode.vst_ino != 0 {
                let path = withUnsafeBytes(of: &region.prp_vip.vip_path) { bytes in
                    String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                guard !path.isEmpty else { return false }
                if path.contains(".component/Contents/MacOS/") {
                    guard vnode.vst_dev == UInt32(bitPattern: file.st_dev), vnode.vst_ino == file.st_ino,
                          vnode.vst_size == file.st_size else { return false }
                    found = true
                }
            }
            let (next, overflow) = info.pri_address.addingReportingOverflow(info.pri_size)
            guard !overflow, next > address else { return false }
            address = next
        }
        return false
    }

    // Retain the endpoints, not their hashes. A replacement with identical
    // labels must obtain a new reference. Only the last verified binding lives.
    final class Binding: @unchecked Sendable {
        private let lock = NSLock()
        private var held: (key: String, owner: pid_t, signature: String, elements: [AXUIElement])?

        func resolve(_ key: String?, owner: pid_t, signature: String, elements: [AXUIElement]) -> String? {
            lock.lock()
            defer { lock.unlock() }
            if let old = held, old.owner == owner, old.signature == signature,
               old.elements.elementsEqual(elements, by: { CFEqual($0, $1) }) {
                return key == nil || key == old.key ? old.key : nil
            }
            held = nil
            guard key == nil else { return nil }
            let fresh = signature + "/" + UUID().uuidString
            held = (fresh, owner, signature, elements)
            return fresh
        }

        func invalidate() {
            lock.lock()
            held = nil
            lock.unlock()
        }
    }

    static let binding = Binding()

    static func percent(_ rows: [ControlsViewParameterEnumerator.RowObservation]) -> Double? {
        let hits = rows.filter { $0.observedLabel == "Mix:" }
        guard hits.count == 1, let row = hits.first, row.cellCount == 1,
              row.controlRoles == ["AXSlider", "AXSlider"],
              let first = row.controlValues.first, let number = first?.jsonValue as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), (0...10000).contains(number.doubleValue),
              row.controlValues.allSatisfy({ ($0?.jsonValue as? NSNumber) == number }) else { return nil }
        return number.doubleValue / 100
    }

    struct Sample {
        let raw: Int
        let slider: AXUIElement
        let manifest: PluginCapabilityManifest
        let peers: [ControlsViewParameterEnumerator.RowObservation]

        let layout: String

        var parameter: String { "mix@\(manifest.buildFingerprint)/\(layout)" }

        var unreadPeerRows: [Int] {
            peers.filter { $0.controlValues.contains(nil) }.map(\.rowIndex)
        }

        func agreesWithPeers(of other: Sample) -> Bool {
            peers.elementsEqual(other.peers, by: { lhs, rhs in
                guard lhs.rowIndex == rhs.rowIndex, lhs.observedLabel == rhs.observedLabel,
                      lhs.controlRoles == rhs.controlRoles, lhs.cellCount == rhs.cellCount else { return false }
                if let a = lhs.valueDescription, let b = rhs.valueDescription, a != b { return false }
                if let a = lhs.valueIsSettable, let b = rhs.valueIsSettable, a != b { return false }
                return lhs.controlValues.elementsEqual(rhs.controlValues, by: { a, b in
                    a == nil || b == nil || a == b
                })
            })
        }

        // Only the separately measured two-slider binding is in this allowlist.
        // The enumerator's read-only parameters never enter the write manifest.
        func permits(_ requested: String) -> Bool {
            let ref = TargetReference(rawValue: parameter)
            let qualified = PluginCapabilityManifest(
                provider: manifest.provider, pluginName: manifest.pluginName, buildFingerprint: build,
                uiSignatureFingerprint: manifest.uiSignatureFingerprint,
                parameters: [GenericPluginParameter(parameterRef: ref, name: "Mix", valueKind: .exactWriteReadback,
                                                    controlRole: .slider, page: 0, index: 7)],
                approved: manifest.pluginName == "Raum" && manifest.provider == .controlsViewAX
                    && manifest.buildFingerprint == build,
                manifestFingerprint: manifest.manifestFingerprint)
            return validateHostWrite(manifest: qualified, parameterRef: TargetReference(rawValue: requested),
                                     currentBuildFingerprint: manifest.buildFingerprint,
                                     currentUISignature: manifest.uiSignatureFingerprint).isEmpty
        }
    }

    static func raw(percent: Double) -> Int? {
        switch percent {
        case 50: 5000
        case 80: 8000
        default: nil
        }
    }

    static func sample(_ observation: ControlsViewParameterEnumerator.Result, window: AXUIElement,
                       runtime: AXHelpers.Runtime) -> Sample? {
        let rows = observation.rowObservations
        // Logic 13.0 (7801) exposed MixLock after Freeze on the Mono->Stereo
        // insert. Pin each order separately. The binding hashes the actual order.
        var labels = ["Sync:", "Predelay:", "-", "-", "Feedback:", "Low Cut:", "High Cut:", "Mix:",
                      "Mode:", "Diffusion:", "Size:", "Decay:", "Density:", "Modulation:",
                      "Damp:", "Reverb:", "Freeze:"]
        labels.insert("MixLock:", at: rows.last?.observedLabel == "MixLock:" ? labels.count : 8)
        guard observation.manifest.pluginName == "Raum", observation.manifest.buildFingerprint == build,
              observation.manifest.provider == .controlsViewAX,
              rows.elementsEqual(labels, by: { row, expected in
                  guard let label = row.observedLabel else { return false }
                  return label == expected || (expected == "-" && label == "-:")
              }),
              rows.allSatisfy({ row in
                  guard row.cellCount == 1, row.controlValues.count == row.controlRoles.count else { return false }
                  switch row.observedLabel {
                  case "Sync:", "MixLock:": return row.controlRoles == ["AXCheckBox"]
                  case "Freeze:": return row.controlRoles == ["AXPopUpButton"]
                  default: return row.controlRoles == ["AXSlider", "AXSlider"]
                  }
              }),
              rows[7].controlRoles == ["AXSlider", "AXSlider"],
              case let .success(controls) = ControlsViewBooleanParameterWriter.rowControls(
                label: "Mix:", in: window, runtime: runtime),
              case let .read(value, display) = ControlsViewParameterReader.observe(
                kind: .numericDisplay, label: "Mix:", in: window, runtime: runtime),
              let number = value as? Double, let raw = Int(exactly: number),
              rows[7].controlValues.allSatisfy({ ($0?.jsonValue as? NSNumber)?.doubleValue == number }),
              (raw == 5000 || raw == 8000), display == "\(raw / 100).0 %"
        else { return nil }

        // Select the raw receiver by its missing display, never by AX order.
        var receivers: [AXUIElement] = []
        for control in controls where AXHelpers.getRole(control, runtime: runtime) == "AXSlider" {
            let result: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                control, "AXValueDescription", runtime: runtime)
            switch result {
            case .success(let text) where text == display: continue
            case .success(nil), .success(""): receivers.append(control)
            case .failure(let error) where error.isDefinitiveAbsence: receivers.append(control)
            default: return nil
            }
        }
        guard receivers.count == 1, let slider = receivers.first,
              AXHelpers.getAttribute(slider, "AXEnabled", runtime: runtime) as Bool? == true,
              AXHelpers.isAttributeSettable(slider, "AXValue", runtime: runtime) == true,
              AXHelpers.getAttribute(slider, "AXMinValue", runtime: runtime) as Double? == 0.0,
              AXHelpers.getAttribute(slider, "AXMaxValue", runtime: runtime) as Double? == 10000.0,
              AXHelpers.getAttribute(slider, "AXValue", runtime: runtime) as Double? == number,
              case let .success(final) = ControlsViewBooleanParameterWriter.rowControls(
                label: "Mix:", in: window, runtime: runtime),
              controls.elementsEqual(final, by: { CFEqual($0, $1) }) else { return nil }
        return Sample(raw: raw, slider: slider, manifest: observation.manifest,
                      peers: rows.filter { $0.rowIndex != 7 }, layout: observation.layoutFingerprint)
    }

    enum Outcome: Equatable { case refused, unknown, verified(attempted: Bool) }

    static func apply(_ before: Sample, percent: Int, current: () -> Bool,
                      set: (AXUIElement, Int) -> Bool?, read: () -> Sample?) -> Outcome {
        guard let requested = raw(percent: Double(percent)), current() else { return .refused }
        let attempted = before.raw != requested
        if attempted {
            guard let accepted = set(before.slider, requested) else { return .refused }
            guard accepted else { return .unknown }
        }
        guard current(), let after = read(), current(),
              CFEqual(before.slider, after.slider), before.parameter == after.parameter,
              before.agreesWithPeers(of: after), after.raw == requested else {
            return attempted ? .unknown : .refused
        }
        return .verified(attempted: attempted)
    }
}
