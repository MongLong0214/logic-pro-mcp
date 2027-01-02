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

/// #306. Only a measured build, Controls page and physical row can issue a write reference.
struct MeasuredControl: Sendable {
    let plugin, bundle, bundleID, executable, version, manufacturer, subtype: String
    let componentVersion: UInt32
    let build: String
    let signature: String?
    let name, unit, key, valueKey: String
    let index, maximum, offset, scale: Int
    let allowedValues: [Double]?

    static let raum = MeasuredControl(
        plugin: "Raum", bundle: "Raum", bundleID: "com.native-instruments.Raum.component", executable: "Raum",
        version: "1.3.7", manufacturer: "-NI-", subtype: "Ni$Q", componentVersion: 66311,
        build: "sha256:3b892e9f7376b81564bff6ec2360a20a9911303a3e318727586f6071d870fe15",
        signature: nil, name: "Mix", unit: "%", key: "mix", valueKey: "mix_percent",
        index: 7, maximum: 10000, offset: 0, scale: 100, allowedValues: [50, 80])
    static let table: [MeasuredControl] = [
        raum,
        .init(plugin: "Vinyl", bundle: "iZVinylAUHook", bundleID: "com.izotope.AU.Vinyl", executable: "PluginHooksAU",
              version: "1.13.0.605", manufacturer: "iZtp", subtype: "Vnyl", componentVersion: 68864,
              build: "sha256:1b2e9fec5a7f57edc3bc0a7f1eb38ecf745429a30fc82ccfdb7d849ccb7443c6",
              signature: "559e160bbefd326ba3ee436b927944e022b97867e7ec17bc9c09f7d87cc46650",
              name: "Input Gain", unit: "dB", key: "input_gain", valueKey: "input_gain_db",
              index: 1, maximum: 500, offset: 300, scale: 10, allowedValues: nil),
        .init(plugin: "Trash", bundle: "iZTrashAUHook", bundleID: "com.izotope.AU.BASURA", executable: "PluginHooksAU",
              version: "1.3.0.1012", manufacturer: "iZtp", subtype: "Trsh", componentVersion: 66304,
              build: "sha256:7e29c0a0c15a834e9efc5d5b07047319e7fd25f70b51c8d3e0884a60b5c6675b",
              signature: "d54d6c9f045991035758c54e487ff3f5f8bb91dac62c33e6b085052eadeaed26",
              name: "Global Mix", unit: "%", key: "global_mix", valueKey: "global_mix_percent",
              index: 2, maximum: 100, offset: 0, scale: 1, allowedValues: nil),
    ]

    static func lookup(_ plugin: String) -> Self? { table.first { $0.plugin == plugin } }

    var label: String { name + ":" }
    var prefix: String { key + "@" }
    var buildEvidence: String {
        "Registered AU aufx/\(subtype)/\(manufacturer) and installed \(plugin) \(version) bundle and SHA-256 agree. Logic does not expose the loaded binary of this insert."
    }
    var mappedBuildEvidence: String {
        "The AU registry has no entry. The installed \(plugin) \(version) bundle and SHA-256 agree, and the Audio Unit processes of this Logic map that exact file (device and inode) and no other build."
    }

    /// Which proof established the running build. The registry answers first; the mapped file decides only
    /// when the registry has no entry for the unit. The Info.plist alone is never a proof.
    enum BuildProof: String, Sendable {
        case registry = "registered_au_and_installed_bundle_sha256"
        case mappedFile = "mapped_file_and_installed_bundle_sha256"

        func evidence(for control: MeasuredControl) -> String {
            self == .registry ? control.buildEvidence : control.mappedBuildEvidence
        }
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

        func refusal(for control: MeasuredControl) -> String? {
            switch self {
            case .missing: return "au_registration_missing"
            case .ambiguous: return "au_registration_ambiguous"
            case let .unreadable(status): return "au_version_read_failed_osstatus_\(status)"
            case let .found(value): return value == control.componentVersion ? nil : "au_registered_version_mismatch"
            }
        }
    }

    func registration() -> Registration {
        func code(_ text: String) -> UInt32 { text.utf8.reduce(0) { ($0 << 8) | UInt32($1) } }
        var description = AudioComponentDescription(componentType: kAudioUnitType_Effect,
            componentSubType: code(subtype), componentManufacturer: code(manufacturer),
            componentFlags: 0, componentFlagsMask: 0)
        var version: UInt32 = 0
        guard let component = AudioComponentFindNext(nil, &description) else { return .missing }
        guard AudioComponentFindNext(component, &description) == nil else { return .ambiguous }
        let status = AudioComponentGetVersion(component, &version)
        return status == noErr ? .found(version) : .unreadable(status)
    }

    func matches(info: [String: Any], digest: String, registeredVersion: UInt32?) -> Bool {
        registeredVersion == componentVersion && bundleMatches(info: info, digest: digest)
    }

    func bundleMatches(info: [String: Any], digest: String) -> Bool {
        guard digest == build,
              info["CFBundleIdentifier"] as? String == bundleID,
              info["CFBundleVersion"] as? String == version,
              let units = info["AudioComponents"] as? [[String: Any]], units.count == 1,
              let unit = units.first else { return false }
        return declaresUnit(info) && unit["version"] as? Int == Int(componentVersion)
    }

    func declaresUnit(_ info: [String: Any]) -> Bool {
        (info["AudioComponents"] as? [[String: Any]] ?? []).contains {
            $0["type"] as? String == "aufx" && $0["manufacturer"] as? String == manufacturer
                && $0["subtype"] as? String == subtype
        }
    }

    /// Decides which proof names the running build. `image` is the installed file whose SHA-256 the manifest
    /// names (real path, device, inode). Pure: the process reader and the bundle census are injected.
    func buildProof(registration: Registration, owner: pid_t, image: MappedFile, bundlePath: String,
                    mapped: MappedFileReader, declaringBundles: () -> Int) -> Result<BuildProof, Failure> {
        switch registration {
        case .found(componentVersion): return .success(.registry)
        case .found, .ambiguous, .unreadable: return .failure(Failure(reason: registration.refusal(for: self) ?? "au_registration_unreadable"))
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

    /// Installed bundles (system and user) whose Info.plist declares this unit.
    func liveDeclaringBundles() -> Int {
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
    func host(of window: AXUIElement, table: AXUIElement, slider: AXUIElement,
              registration: Registration, mapped: MappedFileReader = MeasuredControl.liveHostedFiles,
              declaringBundles: (() -> Int)? = nil) -> Result<Host, Failure> {
        let unconfirmed = Failure(reason: "registered_build_or_controls_owner_unconfirmed")
        switch registration {
        case .missing, .found(componentVersion): break
        default: return .failure(Failure(reason: registration.refusal(for: self) ?? "au_registration_unreadable"))
        }
        var logic: pid_t = 0, owner: pid_t = 0, tableOwner: pid_t = 0
        guard AXUIElementGetPid(window, &logic) == .success, logic > 0,
              AXUIElementGetPid(slider, &owner) == .success, owner > 0,
              AXUIElementGetPid(table, &tableOwner) == .success, tableOwner == owner else { return .failure(unconfirmed) }
        if owner != logic {
            guard TCCResponsibility.responsiblePID(for: owner) == logic,
                  let path = TCCResponsibility.executablePath(of: owner),
                  Self.isUnitHost(path) else { return .failure(unconfirmed) }
        }
        let bundle = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/Components/\(self.bundle).component")
        let contents = bundle.appendingPathComponent("Contents")
        let image = contents.appendingPathComponent("MacOS/\(executable)")
        var file = stat()
        guard stat(image.path, &file) == 0,
              let plist = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              info["CFBundleExecutable"] as? String == executable,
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
                          declaringBundles: declaringBundles ?? liveDeclaringBundles).map { Host(owner: owner, proof: $0) }
    }

    // Retain the endpoints, not their hashes. A replacement with identical
    // labels must obtain a new reference.
    final class Binding: @unchecked Sendable {
        final class Entry: @unchecked Sendable {
            let key: String
            let owner: pid_t
            let signature: String
            let elements: [AXUIElement]

            init(_ owner: pid_t, _ signature: String, _ elements: [AXUIElement]) {
                key = signature + "/" + UUID().uuidString
                self.owner = owner
                self.signature = signature
                self.elements = elements
            }
        }

        private let lock = NSLock()
        private var latest: Entry?
        // The last manifest and outstanding inverses own the only strong references.
        private let entries = NSMapTable<NSString, Entry>.strongToWeakObjects()

        func retainForUndo(_ key: String) -> Entry? {
            lock.lock()
            defer { lock.unlock() }
            return entries.object(forKey: key as NSString)
        }

        func resolve(_ key: String?, owner: pid_t, signature: String, elements: [AXUIElement]) -> String? {
            lock.lock()
            defer { lock.unlock() }
            func matches(_ entry: Entry) -> Bool {
                entry.owner == owner && entry.signature == signature &&
                    entry.elements.elementsEqual(elements, by: { CFEqual($0, $1) })
            }
            if let key {
                guard let old = entries.object(forKey: key as NSString) else { return nil }
                guard matches(old) else {
                    entries.removeObject(forKey: key as NSString)
                    if latest === old { latest = nil }
                    return nil
                }
                return key
            }
            if let old = entries.objectEnumerator()?.allObjects.compactMap({ $0 as? Entry }).first(where: matches) {
                latest = old
                return old.key
            }
            let fresh = Entry(owner, signature, elements)
            latest = fresh
            entries.setObject(fresh, forKey: fresh.key as NSString)
            return fresh.key
        }

        func invalidate(_ key: String) {
            lock.lock()
            entries.removeObject(forKey: key as NSString)
            if latest?.key == key { latest = nil }
            lock.unlock()
        }
    }

    static let binding = Binding()

    func observedValue(_ rows: [ControlsViewParameterEnumerator.RowObservation]) -> Double? {
        let hits = rows.filter { $0.commonLabel == label }
        guard hits.count == 1, let row = hits.first, row.cellCount == 1,
              row.controlRoles == ["AXSlider", "AXSlider"],
              let first = row.controlValues.first, let number = first?.jsonValue as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(), (0...Double(maximum)).contains(number.doubleValue),
              row.controlValues.allSatisfy({ ($0?.jsonValue as? NSNumber) == number }) else { return nil }
        return (number.doubleValue - Double(offset)) / Double(scale)
    }

    struct Sample {
        let control: MeasuredControl
        var value: Double { control.value(raw) }
        let raw: Int
        let slider: AXUIElement
        let manifest: PluginCapabilityManifest
        let peers: [ControlsViewParameterEnumerator.RowObservation]

        let layout: String

        var parameter: String { "\(control.prefix)\(manifest.buildFingerprint)/\(layout)" }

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

        // Only the measured binding is in this allowlist.
        // The enumerator's read-only parameters never enter the write manifest.
        func permits(_ requested: String) -> Bool {
            let ref = TargetReference(rawValue: parameter)
            let qualified = PluginCapabilityManifest(
                provider: manifest.provider, pluginName: manifest.pluginName, buildFingerprint: control.build,
                uiSignatureFingerprint: manifest.uiSignatureFingerprint,
                parameters: [GenericPluginParameter(parameterRef: ref, name: control.name, valueKind: .exactWriteReadback,
                                                    controlRole: .slider, page: 0, index: control.index)],
                approved: control.matchesPage(manifest),
                manifestFingerprint: manifest.manifestFingerprint)
            return validateHostWrite(manifest: qualified, parameterRef: TargetReference(rawValue: requested),
                                     currentBuildFingerprint: manifest.buildFingerprint,
                                     currentUISignature: manifest.uiSignatureFingerprint).isEmpty
        }
    }

    func value(_ raw: Int) -> Double { Double(raw - offset) / Double(scale) }

    func raw(_ requested: Double) -> Int? {
        guard let position = Int(exactly: requested * Double(scale) + Double(offset)),
              (0...maximum).contains(position), value(position) == requested,
              allowedValues?.contains(requested) ?? true else { return nil }
        return position
    }

    func neighbours(_ requested: Double) -> [Double]? {
        guard raw(requested) == nil else { return nil }
        let steps = allowedValues ?? (0...maximum).map(value)
        guard let lower = steps.last(where: { $0 < requested }),
              let upper = steps.first(where: { $0 > requested }) else { return nil }
        return [lower, upper]
    }

    func invalidValue(_ operation: String, _ value: Double) -> ChannelResult {
        var extras: [String: Any] = ["operation": operation, "unit": unit, "write_attempted": false,
                                    "safe_to_retry": false, "what_was_observed": "Outside the measured range"]
        if let steps = neighbours(value) {
            extras["status"] = "between_steps"
            extras["neighbouring_values"] = steps
            extras["what_was_observed"] = "\(name) has no \(value) \(unit). The steps beside it are \(steps[0]) and \(steps[1])."
        }
        return .error(HonestContract.encodeV2StateC(error: .invalidParams, extras: extras))
    }

    func display(_ value: Double) -> String {
        if unit == "dB" { return String(format: abs(value) < 10 ? "%+.2f" : "%+.1f", value) }
        return String(format: "%.1f", value) + (plugin == "Raum" ? " %" : "")
    }

    func matchesPage(_ manifest: PluginCapabilityManifest) -> Bool {
        manifest.pluginName == plugin && manifest.buildFingerprint == build && manifest.provider == .controlsViewAX
            && (signature == nil || (manifest.commonSignatureFingerprint ?? manifest.uiSignatureFingerprint) == signature)
    }

    func sample(_ observation: ControlsViewParameterEnumerator.Result, window: AXUIElement,
                runtime: AXHelpers.Runtime) -> Sample? {
        let rows = observation.rowObservations
        guard matchesPage(observation.manifest), rows.indices.contains(index) else { return nil }
        if plugin == "Raum" {
            // Logic 13.0 (7801) exposed MixLock after Freeze on the Mono->Stereo
            // insert. Pin each order separately. The binding hashes the actual order.
            var labels = ["Sync:", "Predelay:", "-", "-", "Feedback:", "Low Cut:", "High Cut:", "Mix:",
                          "Mode:", "Diffusion:", "Size:", "Decay:", "Density:", "Modulation:",
                          "Damp:", "Reverb:", "Freeze:"]
            labels.insert("MixLock:", at: rows.last?.commonLabel == "MixLock:" ? labels.count : 8)
            guard rows.elementsEqual(labels, by: { row, expected in
                      guard let label = row.commonLabel else { return false }
                      return label == expected || (expected == "-" && label == "-:")
                  }),
                  rows.allSatisfy({ row in
                      guard row.cellCount == 1, row.controlValues.count == row.controlRoles.count else { return false }
                      switch row.commonLabel {
                      case "Sync:", "MixLock:": return row.controlRoles == ["AXCheckBox"]
                      case "Freeze:": return row.controlRoles == ["AXPopUpButton"]
                      default: return row.controlRoles == ["AXSlider", "AXSlider"]
                      }
                  }) else { return nil }
        }
        guard rows[index].commonLabel == label, rows[index].cellCount == 1,
              rows[index].controlValues.count == 2,
              rows[index].controlRoles == ["AXSlider", "AXSlider"],
              case let .success(controls) = ControlsViewBooleanParameterWriter.rowControls(
                label: label, in: window, runtime: runtime),
              case let .read(value, display) = ControlsViewParameterReader.observe(
                kind: .numericDisplay, label: label, in: window, runtime: runtime),
              let number = value as? Double, let raw = Int(exactly: number), (0...maximum).contains(raw),
              rows[index].controlValues.allSatisfy({ ($0?.jsonValue as? NSNumber)?.doubleValue == number }),
              self.raw(self.value(raw)) == raw, display == self.display(self.value(raw))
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
              AXHelpers.getAttribute(slider, "AXMaxValue", runtime: runtime) as Double? == Double(maximum),
              AXHelpers.getAttribute(slider, "AXValue", runtime: runtime) as Double? == number,
              case let .success(final) = ControlsViewBooleanParameterWriter.rowControls(
                label: label, in: window, runtime: runtime),
              controls.elementsEqual(final, by: { CFEqual($0, $1) }) else { return nil }
        return Sample(control: self, raw: raw, slider: slider, manifest: observation.manifest,
                      peers: rows.filter { $0.rowIndex != index }, layout: observation.layoutFingerprint)
    }

    enum Outcome: Equatable { case refused, unknown, verified(attempted: Bool) }

    func apply(_ before: Sample, value: Double, current: () -> Bool,
               set: (AXUIElement, Int) -> Bool?, read: () -> Sample?) -> Outcome {
        guard before.control.build == build, let requested = raw(value), current() else { return .refused }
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
