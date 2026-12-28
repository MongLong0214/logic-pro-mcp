import ApplicationServices
import AudioToolbox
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

    static let buildEvidence = "Registered AU aufx/Ni$Q/-NI- and installed Raum 1.3.7 bundle and SHA-256 agree. Logic does not expose the loaded binary of this insert."
    static let mappedBuildEvidence = "The AU registry has no entry. The installed Raum 1.3.7 bundle and SHA-256 agree, and the Audio Unit processes of this Logic map that exact file (device and inode) and no other build."

    /// Which proof established the running build. The registry answers first; the mapped file decides only
    /// when the registry has no entry for the unit. The Info.plist alone is never a proof.
    enum BuildProof: String, Sendable {
        case registry = "registered_au_and_installed_bundle_sha256"
        case mappedFile = "mapped_file_and_installed_bundle_sha256"

        var evidence: String { self == .registry ? RaumMix.buildEvidence : RaumMix.mappedBuildEvidence }
    }

    struct Failure: Error, Equatable { let reason: String }
    struct Host: Equatable { let owner: pid_t; let proof: BuildProof }

    /// One file-backed mapping of a process.
    struct MappedFile: Hashable, Sendable { let path: String; let device: UInt32; let inode: UInt64 }
    typealias MappedFileReader = (pid_t) -> [MappedFile]?

    enum Registration {
        case missing, ambiguous, unreadable(OSStatus), found(UInt32)

        var version: UInt32? {
            if case let .found(value) = self { return value }
            return nil
        }

        var refusal: String? {
            switch self {
            case .missing: return "au_registration_missing"
            case .ambiguous: return "au_registration_ambiguous"
            case let .unreadable(status): return "au_version_read_failed_osstatus_\(status)"
            case let .found(value): return value == 66311 ? nil : "au_registered_version_mismatch"
            }
        }
    }

    static func registration() -> Registration {
        // aufx / Ni$Q / -NI-. No wildcard fields and no separate AU instance.
        var description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
            componentSubType: 0x4E692451, componentManufacturer: 0x2D4E492D,
            componentFlags: 0, componentFlagsMask: 0)
        var version: UInt32 = 0
        guard let component = AudioComponentFindNext(nil, &description) else { return .missing }
        guard AudioComponentFindNext(component, &description) == nil else { return .ambiguous }
        let status = AudioComponentGetVersion(component, &version)
        return status == noErr ? .found(version) : .unreadable(status)
    }

    static func matches(info: [String: Any], digest: String, registeredVersion: UInt32?) -> Bool {
        registeredVersion == 66311 && bundleMatches(info: info, digest: digest)
    }

    static func bundleMatches(info: [String: Any], digest: String) -> Bool {
        guard digest == build,
              info["CFBundleIdentifier"] as? String == "com.native-instruments.Raum.component",
              info["CFBundleVersion"] as? String == "1.3.7",
              let units = info["AudioComponents"] as? [[String: Any]], units.count == 1,
              let unit = units.first else { return false }
        return declaresUnit(info) && unit["version"] as? Int == 66311
    }

    static func declaresUnit(_ info: [String: Any]) -> Bool {
        (info["AudioComponents"] as? [[String: Any]] ?? []).contains {
            $0["type"] as? String == "aufx" && $0["manufacturer"] as? String == "-NI-"
                && $0["subtype"] as? String == "Ni$Q"
        }
    }

    /// Decides which proof names the running build. `image` is the installed file whose SHA-256 the manifest
    /// names (real path, device, inode). Pure: the process reader and the bundle census are injected.
    static func buildProof(registration: Registration, owner: pid_t, image: MappedFile, bundlePath: String,
                           mapped: MappedFileReader, declaringBundles: () -> Int) -> Result<BuildProof, Failure> {
        switch registration {
        case .found(66311): return .success(.registry)
        case .found, .ambiguous, .unreadable: return .failure(Failure(reason: registration.refusal ?? "au_registration_unreadable"))
        case .missing: break
        }
        func refused(_ why: String) -> Result<BuildProof, Failure> {
            .failure(Failure(reason: "au_registration_missing_and_mapped_file_\(why)"))
        }
        guard let files = mapped(owner) else { return refused("process_unreadable") }
        // Code only: a picture or font of the bundle may be mapped beside it and says nothing about the build.
        let inBundle = Set(files.filter { $0.path.hasPrefix(bundlePath + "/Contents/MacOS/") })
        guard !inBundle.isEmpty else { return refused("nothing_mapped") }
        guard inBundle.count == 1, let file = inBundle.first else { return refused("several_files_mapped") }
        guard file.path == image.path else { return refused("other_path") }
        guard file.device == image.device, file.inode == image.inode else { return refused("other_inode") }
        guard declaringBundles() == 1 else { return refused("several_bundles_declare_unit") }
        return .success(.mappedFile)
    }

    /// Mapped vnodes of `pid` through PROC_PIDREGIONPATHINFO (same user, no root). Bounded in regions and
    /// time; a walk that does not reach the end of the address space is unreadable, never partial.
    static func liveMappedFiles(_ pid: pid_t) -> [MappedFile]? {
        var info = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        let deadline = DispatchTime.now() + .seconds(2)
        var address: UInt64 = 0
        var found = Set<MappedFile>()
        for regions in 0..<200_000 {
            guard DispatchTime.now() < deadline else { return nil }
            let got = proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &info, size)
            if got == 0 { return regions > 0 ? Array(found) : nil }
            guard got == size else { return nil }
            let path = withUnsafeBytes(of: info.prp_vip.vip_path) {
                String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
            }
            if !path.isEmpty {
                found.insert(MappedFile(path: path, device: info.prp_vip.vip_vi.vi_stat.vst_dev,
                                        inode: info.prp_vip.vip_vi.vi_stat.vst_ino))
            }
            let end = info.prp_prinfo.pri_address &+ info.prp_prinfo.pri_size
            guard end > address else { return nil }
            address = end
        }
        return nil
    }

    /// Logic 13.0.1 draws the Controls view itself and runs the unit in Apple's AUHostingServiceXPC_arrow
    /// (12-28). When Logic owns the view, every such host this Logic answers for counts, and Logic too.
    static func hostedFiles(_ owner: pid_t, hosts: (pid_t) -> [pid_t]?, read: MappedFileReader) -> [MappedFile]? {
        guard let hosts = hosts(owner) else { return nil }
        var found = Set<MappedFile>()
        for pid in [owner] + hosts {
            guard let files = read(pid) else { return nil }
            found.formUnion(files)
        }
        return Array(found)
    }

    static func isUnitHost(_ path: String) -> Bool {
        path.hasPrefix("/System/Library/") && path.contains("/AUHostingService")
    }

    static func liveUnitHosts(_ logic: pid_t) -> [pid_t]? {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard count > 0, Int(count) < pids.count else { return nil }
        return pids.prefix(Int(count)).filter { pid in
            guard pid > 0, pid != logic, let path = TCCResponsibility.executablePath(of: pid), isUnitHost(path) else { return false }
            return TCCResponsibility.responsiblePID(for: pid) == logic
        }
    }

    static func liveHostedFiles(_ owner: pid_t) -> [MappedFile]? {
        hostedFiles(owner, hosts: liveUnitHosts, read: liveMappedFiles)
    }

    /// Installed bundles (system and user) whose Info.plist declares aufx/Ni$Q/-NI-.
    static func liveDeclaringBundles() -> Int {
        let roots = ["/Library/Audio/Plug-Ins/Components",
                     NSHomeDirectory() + "/Library/Audio/Plug-Ins/Components"]
        return roots.reduce(0) { count, root in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            return count + names.filter { $0.hasSuffix(".component") }.filter {
                guard let data = FileManager.default.contents(atPath: root + "/" + $0 + "/Contents/Info.plist"),
                      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { return false }
                return declaresUnit(info)
            }.count
        }
    }

    // Logic owns its Controls view. The PID binds the physical AX endpoints; the installed bundle and either
    // the registry or the file its Audio Unit processes map establish the build.
    static func host(of window: AXUIElement, table: AXUIElement, slider: AXUIElement,
                     registration: Registration, mapped: MappedFileReader = RaumMix.liveHostedFiles,
                     declaringBundles: () -> Int = RaumMix.liveDeclaringBundles) -> Result<Host, Failure> {
        let unconfirmed = Failure(reason: "registered_build_or_controls_owner_unconfirmed")
        switch registration {
        case .missing, .found(66311): break
        default: return .failure(Failure(reason: registration.refusal ?? "au_registration_unreadable"))
        }
        var logic: pid_t = 0, owner: pid_t = 0, tableOwner: pid_t = 0
        guard AXUIElementGetPid(window, &logic) == .success, logic > 0,
              AXUIElementGetPid(slider, &owner) == .success, owner > 0,
              AXUIElementGetPid(table, &tableOwner) == .success, tableOwner == owner else { return .failure(unconfirmed) }
        if owner != logic {
            guard TCCResponsibility.responsiblePID(for: owner) == logic,
                  let path = TCCResponsibility.executablePath(of: owner),
                  isUnitHost(path) else { return .failure(unconfirmed) }
        }
        let bundle = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/Components/Raum.component")
        let contents = bundle.appendingPathComponent("Contents")
        let image = contents.appendingPathComponent("MacOS/Raum")
        var file = stat()
        guard stat(image.path, &file) == 0,
              let plist = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let bytes = try? Data(contentsOf: image, options: .mappedIfSafe),
              bundleMatches(info: info, digest: "sha256:" + SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined())
        else { return .failure(unconfirmed) }

        var final = stat()
        guard stat(image.path, &final) == 0,
              file.st_dev == final.st_dev, file.st_ino == final.st_ino,
              file.st_ctimespec.tv_sec == final.st_ctimespec.tv_sec,
              file.st_ctimespec.tv_nsec == final.st_ctimespec.tv_nsec else { return .failure(unconfirmed) }
        let installed = MappedFile(path: image.resolvingSymlinksInPath().path,
                                   device: UInt32(bitPattern: file.st_dev), inode: file.st_ino)
        return buildProof(registration: registration, owner: owner, image: installed,
                          bundlePath: bundle.resolvingSymlinksInPath().path, mapped: mapped,
                          declaringBundles: declaringBundles).map { Host(owner: owner, proof: $0) }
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
