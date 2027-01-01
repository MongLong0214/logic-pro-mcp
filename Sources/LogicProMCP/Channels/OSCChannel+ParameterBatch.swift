import CryptoKit
import Foundation

/// #955, #299, #862: every parameter of one plug-in at once over Logic's OSC surface. Read them all, write a
/// checked list, put back what a call wrote. One selection, one plug-in focus, one page walk per call; each
/// write is read right before and proved from the text Logic shows after it.
extension OSCChannel {
    /// One parameter as Logic's pages show it.
    struct SurfaceValue: Sendable, Equatable {
        /// 1-based place among the plug-in's surface parameters: tells two of one name apart.
        let position: Int
        let name: String
        let location: PluginParamIndexMap.Location
        let control: Double?
        let display: String?
    }

    /// What a requested row must end as.
    struct WantedValue: Sendable, Equatable {
        let control: Double
        /// The text Logic must show; nil with no `number`: the control value alone is proved.
        let display: String?
        /// The number that text must read as, in the parameter's unit.
        var number: Double?

        func holds(_ control: Double, _ display: String) -> Bool {
            if let number { return OSCDisplayValue.number(display).map { abs($0 - number) < 1e-6 } ?? false }
            return abs(control - self.control) <= OSCChannel.controlEchoTolerance && (self.display ?? display) == display
        }

        var text: String? { display ?? number.map { String($0) } }
    }

    struct WrittenParameter: Sendable, Equatable {
        let param: String
        let position: Int
        let name: String
        let before: WantedValue
        let after: WantedValue
        var relinquished = false

        // An echo tolerance is useful for a request. Ownership of an observed
        // value requires the exact step, even when two steps render the same text.
        func owns(_ control: Double, _ display: String) -> Bool {
            !relinquished && after.control == control && after.display == display
        }
    }

    /// One confirmed list, by its idempotency key. Lives as long as the server.
    struct AppliedParameters: Sendable {
        let digest: String
        let target: [String]
        let originalCircuit: SurfaceValue?
        var written: [WrittenParameter]
        var response: String
        var succeeded: Bool
        var measuredControl: MeasuredControl?
        var undoBinding: MeasuredControl.Binding.Entry?
        var before: [SurfaceValue] = []
        /// What was written to. The target's own name can be a cut one that another plug-in shares.
        var plugin = ""

        // A partial undo may leave work for a later call. It may never reacquire
        // a row already restored or observed in somebody else's hands.
        mutating func releaseSettledRows(_ rows: [[String: Any]]) {
            for row in rows {
                guard row["released"] as? Bool == true || row["status"] as? String == "changed_by_others",
                      let position = row["position"] as? Int,
                      let index = written.firstIndex(where: { $0.position == position }) else { continue }
                written[index].relinquished = true
            }
        }
    }

    struct FocusedPlugin {
        let selected: (name: String, number: Int)
        let surfaceName: String
        /// The plug-in as its insert slot names it, and as the focused plug-in names itself.
        let slotTarget: OSCPluginTarget
        let target: OSCPluginTarget
        var name: String { target.fullName(shown: surfaceName) }
        let track: Int
        let insert: Int
        var projectPath: String?

        var identity: [String: Any] {
            ["track_index": track, "track_name": selected.name, "insert": insert, "insert_index": insert,
             "plugin_id": target.identity, "plugin_name": name,
             "insert_bypassed": surfaceName.hasPrefix("*")]
        }
    }

    enum FocusOutcome {
        case focused(FocusedPlugin)
        case refused(ChannelResult)
    }

    /// Proves project, track, insert and plug-in, and puts the surface on it.
    func focus(_ operation: String, _ params: [String: String], write: Bool) async -> FocusOutcome {
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let insert = params["insert"].flatMap(Int.init), (0..<Self.insertSlotCount).contains(insert),
              let plugin = params["plugin"].flatMap(OSCPluginTarget.init(requested:)) else {
            return .refused(refuse(operation, "track, insert 0…11 and plugin are required"))
        }
        if PluginParamIndexMaps.pageAccessUnverified(plugin) {
            return .refused(refuse(operation, "\(plugin.name) has no measured OSC parameter pages (page access unverified)"))
        }
        if let refusal = await preflight(operation, params, write: write) { return .refused(refusal) }
        guard let selected = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return .refused(refuse(operation, selectionRefusal ?? "the selected track could not be proved to be track \(track)"))
        }
        guard let surfaceName = await insertName(plugin, at: insert) else {
            return .refused(refuse(operation, "insert \(insert) is not the only \(plugin.identity) on '\(selected.name)'"))
        }
        guard let focused = await focusPlugin(plugin, insert: insert) else {
            return .refused(refuse(operation, "the surface's plug-in focus could not be moved to insert \(insert)"))
        }
        return .focused(.init(selected: selected, surfaceName: surfaceName, slotTarget: plugin, target: focused, track: track, insert: insert, projectPath: params["project_expected_path"]))
    }

    /// Every parameter once, in Logic's order. Nil when a page could not be proved.
    private func readSurface(_ plugin: FocusedPlugin) async -> (values: [SurfaceValue], proof: String?, stop: String?, pages: Int)? {
        guard let walk = await walkAllPages(pluginName: plugin.name) else { return nil }
        guard walk.map.pageCount > 0 || walk.stop != nil else { return nil }
        var seen = Set<Int>()
        var values: [SurfaceValue] = []
        // Compute each overlap once, rather than walking every preceding page for every slot.
        var start = 0
        for page in walk.map.pages.keys.sorted() {
            if page > 1 { start += walk.map.overlapShift(page) ?? Self.parameterSlotCount }
            for slot in (walk.map.pages[page] ?? [:]).keys.sorted() {
                let location = PluginParamIndexMap.Location(page: page, slot: slot)
                let position = start + slot
                guard let name = walk.map.pages[page]?[slot] else { return nil }
                let reading = walk.readings[location]
                if !seen.insert(position).inserted {
                    guard let index = values.firstIndex(where: { $0.position == position }),
                          values[index].name == name else { return nil }
                    let first = values[index]
                    if let control = first.control, let reading, control == reading.control, first.display == reading.display { continue }
                    // Keep the proven layout, never either sample of an uncertain value.
                    values[index] = .init(position: position, name: name, location: first.location,
                                          control: nil, display: nil)
                    continue
                }
                values.append(.init(position: position, name: name, location: location,
                                    control: reading?.control, display: reading?.display))
            }
        }
        guard await stillFocused(plugin) else { return nil }
        let known = OSCParameterTable.startState[plugin.target.identity] != nil
        let proof = walk.proof ?? (known && walk.stop == nil ? "measured_layout" : nil)
        return (values, proof, walk.stop, walk.map.pages.count)
    }

    private func stillFocused(_ plugin: FocusedPlugin) async -> Bool {
        if let path = plugin.projectPath {
            guard let current = await host.frontDocumentPath(), AppleScriptChannel.projectPathsMatch(path, current) else { return false }
        }
        guard await latestText("/3/trackname") == plugin.selected.name,
              await latestNumber("/3/track#") == Double(plugin.selected.number),
              let focusedName = await latestText("/3/pluginname"), plugin.target.matches(surfaceName: focusedName),
              await insertName(plugin.slotTarget, at: plugin.insert) == plugin.surfaceName else { return false }
        return true
    }

    // Slot identity requires the layout. Only requested controls need readable values.
    private func surfaceValues(_ plugin: FocusedPlugin) async -> [SurfaceValue]? {
        guard let (values, proof, _, _) = await readSurface(plugin), proof != nil, !values.isEmpty else { return nil }
        if let layout = OSCParameterTable.startState[plugin.target.identity] {
            guard layout.count == values.count, zip(layout, values).allSatisfy({ expected, actual in
                expected.position == actual.position && expected.name == actual.name
            }) else { return nil }
        }
        return values
    }

    // A walk starting on page one can reuse the write echo (focusMark predates it).
    // Force a blank and return before certifying either application or restoration.
    private func verifiedSurfaceAfterWrites(_ plugin: FocusedPlugin) async -> [SurfaceValue]? {
        guard await stillFocused(plugin), await refreshPage(), await stillFocused(plugin) else { return nil }
        return await surfaceValues(plugin)
    }

    static func row(_ value: SurfaceValue, plugin: String) -> [String: Any] {
        var row: [String: Any] = [
            "param": value.name, "position": value.position, "control": value.control.map { $0 as Any } ?? NSNull(),
            "display": value.display.map { $0 as Any } ?? NSNull(),
        ]
        if let entry = OSCParameterTable.entry(plugin: plugin, surfaceName: value.name) {
            row["param_key"] = entry.key
            row["unit"] = entry.unit
            if let display = value.display, let shown = entry.value(ofDisplay: display) { row["value"] = shown }
        }
        return row
    }

    // MARK: - Read all, compare

    func getParameters(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.get_parameters_verified"
        let earlier: [[String: Any]]?
        if let raw = params["compare_to"] {
            guard let rows = Self.rows(raw) else { return refuse(operation, "compare_to must be a non-empty list of parameters") }
            earlier = rows
        } else { earlier = nil }
        let plugin: FocusedPlugin
        switch await focus(operation, params, write: false) {
        case .refused(let result): return result
        case .focused(let focused): plugin = focused
        }
        guard let (values, proof, stop, pages) = await readSurface(plugin) else {
            return refuse(operation, "the plug-in's parameter pages could not be read in full")
        }
        let endProven = proof != nil
        guard !values.isEmpty || stop != nil else { return refuse(operation, "Logic shows no parameter of this plug-in on its surface") }
        var unread = values.filter { $0.control == nil || $0.display == nil }.map(\.name)
        for expected in OSCParameterTable.startState[plugin.target.identity] ?? [] {
            if !values.contains(where: { $0.position == expected.position && $0.name == expected.name }) {
                unread.append(expected.name)
            }
        }
        var extras: [String: Any] = [
            "operation": operation, "verify_source": "osc_echo", "observation_scope": "all_surface_parameters",
            "target_identity": plugin.identity, "parameters": values.map { Self.row($0, plugin: plugin.target.identity) },
            "complete": endProven && unread.isEmpty, "unread": unread, "atomic_snapshot": false, "write_attempted": false,
            "not_on_surface": OSCParameterTable.notOnSurface[plugin.target.identity] ?? [],
        ]
        extras["pages_read"] = pages
        extras["end_proof"] = proof
        if !endProven { extras["unread_reason"] = stop ?? "last parameter page not confirmed" }
        else if !unread.isEmpty { extras["unread_reason"] = "missing or inconsistent OSC slot, control or display feedback" }
        if let earlier { extras["comparison"] = Self.compare(earlier, values, plugin: plugin.target.identity) }
        return .success(endProven && unread.isEmpty ? HonestContract.encodeV2StateA(extras: extras)
            : HonestContract.encodeV2StateB(reason: .readbackUnavailable, extras: extras))
    }

    /// `earlier` (rows of an earlier read) against now: what changed, what is gone, what is new.
    static func compare(_ earlier: [[String: Any]], _ now: [SurfaceValue], plugin: String) -> [String: Any] {
        var left = now
        var changed: [[String: Any]] = [], missing: [String] = [], same = 0, unknown: [String] = []
        for row in earlier {
            let name = row["param"] as? String ?? ""
            guard let index = left.firstIndex(where: { matches($0, row, plugin: plugin) }) else { missing.append(name); continue }
            let value = left.remove(at: index)
            guard let was = row["display"] as? String, let shown = value.display else { unknown.append(name); continue }
            guard let before = JSONInspector.number(of: row["control"] ?? NSNull()), let current = value.control else {
                unknown.append(name); continue
            }
            if was == shown, current == before { same += 1; continue }
            changed.append(["param": value.name, "position": value.position, "before": was, "after": shown,
                            "control_before": row["control"] ?? NSNull(), "control_after": value.control.map { $0 as Any } ?? NSNull()])
        }
        return ["changed": changed, "same": same, "missing": missing, "extra": left.map(\.name), "unknown": unknown,
                "equal": changed.isEmpty && missing.isEmpty && left.isEmpty && unknown.isEmpty]
    }

    private static func matches(_ value: SurfaceValue, _ row: [String: Any], plugin: String) -> Bool {
        guard let name = (row["param"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return false }
        if let position = row["position"], JSONInspector.integer(of: position) != value.position { return false }
        if PluginParamIndexMap.normalized(name) == PluginParamIndexMap.normalized(value.name) { return true }
        guard let entry = OSCParameterTable.entry(plugin: plugin, param: name) else { return false }
        return PluginParamIndexMap.normalized(entry.surfaceName) == PluginParamIndexMap.normalized(value.name)
    }

    static func rows(_ raw: String) -> [[String: Any]]? {
        guard let rows = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [[String: Any]], !rows.isEmpty else { return nil }
        return rows
    }

    // MARK: - Check a list

    struct CheckedRow {
        let index: Int
        let param: String
        var status: String
        var detail: String?
        var value: SurfaceValue?
        var wanted: WantedValue?
        var isType = false
    }

    /// Every requested row against what Logic shows now; nothing is written. `status` is `change`,
    /// `unchanged`, or the reason the row cannot be written.
    static func check(_ requests: [[String: Any]], against values: [SurfaceValue], plugin: String) -> [CheckedRow] {
        var rows = requests.enumerated().map { index, request -> CheckedRow in
            let param = (request["param"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var row = CheckedRow(index: index, param: param, status: "invalid_request")
            guard !param.isEmpty else { row.detail = "param is required"; return row }
            if let position = request["position"], (JSONInspector.integer(of: position) ?? 0) < 1 {
                row.detail = "position must be a positive integer"; return row
            }
            let hits = values.filter { matches($0, request, plugin: plugin) }
            guard let value = hits.first else {
                row.status = "unknown_parameter"
                row.detail = OSCParameterTable.absence(plugin: plugin, param: param) ?? "Logic shows no parameter of this name on its surface"
                return row
            }
            guard hits.count == 1 else {
                row.status = "ambiguous_parameter"
                row.detail = "positions \(hits.map(\.position)) carry this name; give position"
                return row
            }
            row.value = value
            let entry = OSCParameterTable.entry(plugin: plugin, surfaceName: value.name)
            row.isType = entry?.key == OSCParameterTable.typeKey
            guard let control = value.control, let display = value.display else { row.status = "not_observed"; return row }
            switch wanted(request, entry: entry) {
            case .failure(let refusal): row.status = refusal.status; row.detail = refusal.detail; return row
            case .success(let wanted): row.wanted = wanted
            }
            if let expected = request["expected_before"], !shows(expected, control: control, display: display,
                    entry: request["unit"] as? String == controlUnit ? nil : entry) {
                row.status = "changed_since_read"
                row.detail = "Logic shows \(display)"
                return row
            }
            let same = row.wanted?.holds(control, display) ?? false
            row.status = same ? "unchanged" : "change"
            return row
        }
        let counts = Dictionary(grouping: rows.compactMap { $0.value?.position }, by: { $0 }).mapValues(\.count)
        for index in rows.indices where (rows[index].value.map { counts[$0.position] ?? 0 } ?? 0) > 1 { rows[index].status = "duplicate_parameter" }
        return rows
    }

    struct RowRefusal: Error { let status: String; let detail: String }

    /// `expected_before` in any form a value may take: Logic's text, a number or a name.
    private static func shows(_ expected: Any, control: Double, display: String, entry: SurfaceParameter?) -> Bool {
        if let text = expected as? String, text == display { return true }
        if let entry {
            guard case .success(let wanted) = entry.wanted(expected) else { return false }
            return wanted.holds(control, display)
        }
        if let number = JSONInspector.number(of: expected) { return Float(number) == Float(control) }
        return false
    }

    /// A row of an earlier read (`control` with `display`), a value in the parameter's own unit, or a bare
    /// control value (`unit: osc_control`).
    static func wanted(_ request: [String: Any], entry: SurfaceParameter?) -> Result<WantedValue, RowRefusal> {
        if let unit = request["unit"], !(unit is String) {
            return .failure(.init(status: "invalid_request", detail: "unit must be a string"))
        }
        if let nearest = request["nearest"], !JSONInspector.isBoolean(nearest) {
            return .failure(.init(status: "invalid_request", detail: "nearest must be a boolean"))
        }
        if let raw = request["control"] {
            guard let control = JSONInspector.number(of: raw),
                  request["display"] == nil || request["display"] is String,
                  request["value"] == nil || request["display"] != nil,
                  request["unit"] == nil || request["unit"] as? String == controlUnit || request["unit"] as? String == entry?.unit else {
                return .failure(.init(status: "invalid_request", detail: "expected a control or a complete saved row"))
            }
            guard (0...1).contains(control) else { return .failure(.init(status: "out_of_range", detail: "control is 0…1")) }
            if let entry, let text = request["display"] as? String,
               !measuredStep(entry, control: control, display: text) {
                return .failure(.init(status: "invalid_request", detail: "saved control and display disagree"))
            }
            if let value = request["value"] {
                guard let entry, let text = request["display"] as? String,
                      let parsed = entry.value(ofDisplay: text) as? NSObject, parsed.isEqual(value) else {
                    return .failure(.init(status: "invalid_request", detail: "saved value and display disagree"))
                }
            }
            return .success(.init(control: control, display: request["display"] as? String))
        }
        guard let value = request["value"] else { return .failure(.init(status: "invalid_request", detail: "value or control is required")) }
        let unit = request["unit"] as? String
        if unit == controlUnit || (unit == nil && entry == nil) {
            guard let control = JSONInspector.number(of: value), !JSONInspector.isBoolean(value), (0...1).contains(control) else {
                return .failure(.init(status: "out_of_range", detail: "an \(controlUnit) value is a number 0…1"))
            }
            return .success(.init(control: control, display: nil))
        }
        guard let entry else {
            return .failure(.init(status: "invalid_request", detail: "this parameter has no measured unit; use unit \(controlUnit) (0…1)"))
        }
        guard unit == nil || unit == entry.unit else {
            return .failure(.init(status: "invalid_request", detail: "\(entry.key) takes unit \(entry.unit) or \(controlUnit)"))
        }
        // Asked for in so many words: the closest step within the range, which the answer names.
        if let nearest = request["nearest"], JSONInspector.isBoolean(nearest), nearest as? Bool == true,
           let number = JSONInspector.number(of: value), case .failure(let refusal) = entry.wanted(value), refusal.status == "between_steps",
           let step = entry.nearest(number) {
            return entry.wanted(step)
        }
        return entry.wanted(value)
    }

    // Saved defaults are recorded to four decimal places. Check the actual index,
    // including repeated numbers on adjacent detents, without using echo tolerance.
    static func measuredStep(_ entry: SurfaceParameter, control: Double, display: String) -> Bool {
        guard (0...1).contains(control), let value = entry.value(ofDisplay: display) else { return false }
        switch entry.scale {
        case .numbers(let steps):
            let last = Double(steps.count - 1)
            let index = Int((control * last).rounded())
            guard let number = value as? Double else { return false }
            return abs(Double(index) / last - control) <= 0.000051 && abs(steps[index] - number) < 1e-6
        case .choices, .onOff:
            guard case .success(let expected) = entry.wanted(value) else { return false }
            return abs(expected.control - control) <= 0.000051
        }
    }

    static func report(_ row: CheckedRow, request: [String: Any]) -> [String: Any] {
        var out: [String: Any] = ["request_index": row.index, "param": row.param, "requested": request, "status": row.status, "write_attempted": false]
        if let detail = row.detail { out["detail"] = detail }
        if request["nearest"] != nil, let used = row.wanted?.number { out["value_used"] = used }
        if let value = row.value {
            out["surface_name"] = value.name
            out["position"] = value.position
            out["observed_before"] = value.display.map { $0 as Any } ?? NSNull()
            out["control_before"] = value.control.map { $0 as Any } ?? NSNull()
        }
        return out
    }

    // MARK: - Write one slot

    enum SlotWrite: Equatable {
        case notSent(String)
        case shown(control: Double, display: String)
        /// Logic did not answer, or something else moved the control: what it holds is not known.
        case unknown(String)
    }

    /// Shows the page of `location` and returns what Logic shows there now, when the name still matches.
    func slotNow(_ location: PluginParamIndexMap.Location, name: String) async -> (control: Double, display: String)? {
        for _ in 0..<Self.parameterPageLimit {
            guard await hasPageTime(), let page = await latestNumber("/3/page#").map({ Int($0) }) else { return nil }
            if page == location.page { break }
            guard await pageStep(page < location.page, from: page) != nil else { return nil }
        }
        guard await latestNumber("/3/page#").map({ Int($0) }) == location.page,
              await latestText("/3/parname\(location.slot)") == name,
              let control = await latestNumber("/3/par\(location.slot)"),
              let display = await latestText("/3/value\(location.slot)") else { return nil }
        return (control, display)
    }

    /// Logic answers a write within 93 ms or not at all.
    var writeAnswerMs: Int { min(host.echoTimeoutMs, 300) }

    /// In front with the plug-in window closed, Logic takes a value and sends no answer (LB-158). The round trip
    /// over an empty insert slot makes it send the page, with what it holds now. Nil: it did not send it.
    func valueAfterSilentWrite(_ slot: Int) async -> (control: Double, display: String)? {
        guard await refreshPage(), let value = await arrivedParameter(slot), let control = value.control else { return nil }
        return (control, value.display)
    }

    /// Sends one control value and waits until Logic's own answer to it has held.
    func writeSlot(_ slot: Int, _ wanted: WantedValue,
                   retryIfUnchanged previous: (plugin: FocusedPlugin, value: SurfaceValue), repeated: Bool = false,
                   cleanup: Bool = false) async -> SlotWrite {
        let control = wanted.control
        let address = "/3/par\(slot)"
        let (plugin, value) = previous
        func unchanged() async -> Bool {
            // The front-document read can suspend while Logic changes pages.
            guard await stillFocused(plugin),
                  await latestNumber("/3/page#") == Double(value.location.page),
                  await latestText("/3/parname\(slot)") == value.name,
                  let control = await latestNumber(address), control == value.control,
                  let display = await latestText("/3/value\(slot)"), display == value.display else { return false }
            return true
        }
        // A physical setting was already placed on a measured step. A different
        // step and different text are not evidence that we own this value.
        func foreignStep(_ held: Double, _ text: String) -> Bool {
            guard wanted.number != nil || wanted.display != nil else { return false }
            if held == previous.value.control && text == previous.value.display { return false }
            return !wanted.holds(held, text) || abs(held - control) > 0.000051
        }
        guard await unchanged() else {
            let reason = "The target or its value changed before sending to \(address)"
            return repeated ? .unknown(reason) : .notSent(reason)
        }
        let mark = await link.sequence()
        if !cleanup && (listStopped || Task.isCancelled) {
            return repeated ? .unknown("the call was cancelled") : .notSent("the call was cancelled")
        }
        _ = await link.send(address, [.float(Float(control))])
        let sentAt = await link.milliseconds()
        lastWriteAt = sentAt
        guard await link.echo(address, after: mark, timeoutMs: writeAnswerMs) != nil else {
            guard let read = await valueAfterSilentWrite(slot) else {
                return .unknown("Logic did not answer the value written to \(address), and its page could not be read again")
            }
            if foreignStep(read.control, read.display) {
                return .unknown("Logic shows another setting at \(address) after a silent write")
            }
            if wanted.holds(read.control, read.display) {
                return .shown(control: read.control, display: read.display)
            }
            // A nearby step can be Logic rounding the sent Float. Record the actual
            // step so rollback still requires it to be held. A distant edit stays put.
            guard read.display == value.display, read.control == value.control else {
                let roundingRange = Float(control - 0.05)...Float(control + 0.05)
                if roundingRange.contains(Float(read.control)) {
                    return .shown(control: read.control, display: read.display)
                }
                return .unknown("Logic shows \(read.display) after a silent write to \(address)")
            }
            // Sent twice and still the value from before: Logic does not take it, and nothing was changed.
            if repeated { return .shown(control: read.control, display: read.display) }
            // Logic can drop a first zero (LB-171). Send only the freshly confirmed
            // present value before repeating, and check again after waiting for its echo.
            guard await unchanged(), cleanup || (!listStopped && !Task.isCancelled) else {
                return .unknown("The target changed before retrying \(address)")
            }
            let resent = await link.sequence()
            _ = await link.send(address, [.float(Float(read.control))])
            _ = await link.echo(address, after: resent, timeoutMs: writeAnswerMs)
            await quiet(after: resent)
            guard let held = await valueAfterSilentWrite(slot), held.control == read.control,
                  held.display == read.display, await unchanged() else {
                return .unknown("Logic could not confirm the original value before retrying \(address)")
            }
            return await writeSlot(slot, wanted, retryIfUnchanged: previous, repeated: true, cleanup: cleanup)
        }
        let remaining = host.latencyBoundMs - (await link.milliseconds() - sentAt)
        if remaining > 0 { await link.pause(milliseconds: remaining) }
        await quiet(after: mark)
        guard let held = await latestNumber(address), let display = await latestText("/3/value\(slot)") else {
            return .unknown("Logic did not report \(address) after the write")
        }
        if foreignStep(held, display) { return .unknown("Logic shows another setting at \(address)") }
        // A user turning the knob can also be the first echo after a dropped zero.
        if control == 0, !wanted.holds(held, display) {
            return .unknown("Logic reported \(display) instead of the requested zero at \(address)")
        }
        return .shown(control: held, display: display)
    }

    /// Verify a measured setting against Logic’s text. Only roll back an attributable mismatch.
    func writeMeasured(_ operation: String, _ entry: SurfaceParameter, _ wanted: WantedValue, _ location: PluginParamIndexMap.Location,
                       name: String, plugin: FocusedPlugin, requested: String, identity: [String: Any]) async -> ChannelResult {
        guard let before = await slotNow(location, name: name), await stillFocused(plugin) else {
            return refuse(operation, "Logic has not reported the current value of \(entry.surfaceName)")
        }
        var base: [String: Any] = ["requested": requested, "unit": entry.unit, "observed_before": before.display]
        func done(_ control: Double, _ display: String, wrote: Bool) -> ChannelResult {
            base["observed_display"] = display
            base["observed_value"] = entry.value(ofDisplay: display) ?? NSNull()
            base["observed_control"] = control
            base["write_attempted"] = wrote
            if !wrote { base["no_op"] = true }
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base)))
        }
        if wanted.holds(before.control, before.display) { return done(before.control, before.display, wrote: false) }
        let start = SurfaceValue(position: 0, name: name, location: location, control: before.control, display: before.display)
        switch await writeSlot(location.slot, wanted, retryIfUnchanged: (plugin, start)) {
        case .notSent(let why): return refuse(operation, why)
        case .unknown(let why): return unconfirmed(operation, identity: identity, detail: why, extras: base)
        case .shown(let control, let display):
            if wanted.holds(control, display) {
                guard let held = await valueAfterSilentWrite(location.slot),
                      await latestText("/3/parname\(location.slot)") == name,
                      await latestText("/3/trackname") == (identity["track_name"] as? String),
                      wanted.holds(held.control, held.display), await stillFocused(plugin) else {
                    return unconfirmed(operation, identity: identity,
                                       detail: "The refreshed page did not confirm \(entry.surfaceName)", extras: base)
                }
                return done(held.control, held.display, wrote: true)
            }
            base["observed_display"] = display
            let detail = "Logic shows \(display) for \(entry.surfaceName) after \(requested) \(entry.unit) was written"
            let back = WantedValue(control: before.control, display: before.display)
            let appliedValue = SurfaceValue(position: 0, name: name, location: location, control: control, display: display)
            if await stillFocused(plugin), let current = await valueAfterSilentWrite(location.slot),
               current.control == control, current.display == display, await stillFocused(plugin),
               await latestText("/3/parname\(location.slot)") == name,
               await stillFocused(plugin),
               case .shown(let held, let text) = await writeSlot(location.slot, back, retryIfUnchanged: (plugin, appliedValue), repeated: true),
               back.holds(held, text),
               let restored = await valueAfterSilentWrite(location.slot), await stillFocused(plugin),
               await latestText("/3/parname\(location.slot)") == name,
               restored.control == before.control, restored.display == before.display {
                return mismatch(operation, identity: identity, detail: detail, restored: true, extras: base)
            }
            return unconfirmed(operation, identity: identity, detail: detail + "; the value from before could not be restored", extras: base)
        }
    }

    // LB-157 measured the same controls on seven circuits. Do not carry an inverse
    // into another circuit, even if its knob still shows the value we wrote.
    private static func circuit(_ values: [SurfaceValue]) -> SurfaceValue? {
        guard let type = OSCParameterTable.entry(plugin: OSCParameterTable.compressor, param: OSCParameterTable.typeKey),
              let row = values.first, row.position == 1, row.name == type.surfaceName,
              let text = row.display, let control = row.control, let name = type.value(ofDisplay: text),
              case .success(let wanted) = type.wanted(name), wanted.holds(control, text) else { return nil }
        return row
    }

    private func circuitHolds(_ circuit: SurfaceValue?) async -> Bool {
        guard let circuit else { return true }
        guard let current = await slotNow(circuit.location, name: circuit.name) else { return false }
        return current.display == circuit.display && current.control == circuit.control
    }

    // MARK: - Apply

    func applyParameters(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.apply_parameters_verified"
        guard let key = params["idempotency_key"], !key.isEmpty, let raw = params["changes"], let requests = Self.rows(raw) else {
            return refuse(operation, "idempotency_key and a non-empty list of changes are required")
        }
        let target = Self.appliedTarget(params)
        // The dispatcher sorts object keys. Frame each field separately, including the supplied provenance.
        guard let plan = try? JSONEncoder().encode(target + [raw, params["recommendation"] ?? ""]) else {
            return refuse(operation, "the approved plan could not be encoded")
        }
        let digest = SHA256.hash(data: plan).map { String(format: "%02x", $0) }.joined()
        if let earlier = applied[key] {
            guard earlier.digest == digest else {
                return batchFailure(operation, .invalidParams, "idempotency_key \(key) was used for another list or target", written: false,
                                    extras: ["idempotency_conflict": true])
            }
            let message = Self.merging(["replayed": true], into: earlier.response)
            return earlier.succeeded ? .success(message) : .error(message)
        }
        if let rawAdvice = params["recommendation"] {
            guard let insert = params["approved_insert"], insert.hasPrefix("ins_"),
                  let object = JSONInspector.parse(Data(rawAdvice.utf8)) as? [String: String],
                  let fingerprint = object["artifact_fingerprint"],
                  let id = params["plugin"].flatMap(OSCPluginTarget.init(requested:))?.identity,
                  object == PluginsDispatcher.issueAdvice(plugin: id, fingerprint: fingerprint, changes: requests, target: insert)
            else { return refuse(operation, "the insert or settings differ from the issued recommendation") }
        }
        if let control = params["plugin"].flatMap(MeasuredControl.lookup), Self.usesMeasuredControl(requests) {
            if requests.count == 1, let row = requests.first, row["unit"] as? String == control.unit,
               let value = JSONInspector.number(of: row["value"] ?? NSNull()), control.raw(value) == nil {
                return control.invalidValue(operation, value)
            }
            guard requests.count == 1, let request = requests.first,
                  let change = Self.measuredChange(request, control: control), !listStopped else {
                return batchFailure(operation, .invalidParams, "\(control.plugin) accepts one bound \(control.name) row in \(control.unit)",
                                    written: false, extras: [:])
            }
            var record = AppliedParameters(digest: digest, target: target, originalCircuit: nil, written: [], response: "{}", succeeded: false)
            record.measuredControl = control
            let binding = MeasuredControl.binding.retainForUndo(change.ref)
            applied[key] = record
            let result = await measuredWrite(params, control: control, ref: change.ref, value: change.value, expected: change.expected)
            guard result.isSuccess, let data = Self.measuredReceipt(result, control: control, ref: change.ref, value: change.value) else {
                let failed = Self.measuredFailure(operation, result)
                record.response = failed.message
                applied[key] = record
                return failed
            }
            if data.before != change.value {
                record.written = [data.item]
                record.undoBinding = binding
            }
            let entry: [String: Any] = ["param": change.ref, "before": data.before, "observed_after": change.value,
                                        "status": record.written.isEmpty ? "unchanged" : "applied"]
            let message = HonestContract.encodeV2StateA(extras: [
                "operation": operation, "idempotency_key": key, "plan_digest": digest, "entries": [entry],
                "build_evidence": data.evidence, "unread_peer_rows": data.unread,
                "unread_peer_reason": data.unread.isEmpty ? NSNull() : "AXValue unavailable" as Any,
                "provider": "controls_view_ax", "written_count": record.written.count,
                "write_attempted": !record.written.isEmpty, "target_identity": data.identity,
                "undo": record.written.isEmpty ? NSNull() : ["command": "undo_parameters_verified", "idempotency_key": key] as Any,
            ])
            record.response = message
            record.succeeded = true
            applied[key] = record
            return .success(message)
        }
        let plugin: FocusedPlugin
        switch await focus(operation, params, write: true) {
        case .refused(let result): return result
        case .focused(let focused): plugin = focused
        }
        guard let before = await surfaceValues(plugin) else {
            return refuse(operation, "the plug-in's parameter pages could not be read in full")
        }
        let identity = plugin.target.identity
        let checked = Self.check(requests, against: before, plugin: identity)
        var rows = checked.map { Self.report($0, request: requests[$0.index]) }
        var base: [String: Any] = ["idempotency_key": key, "plan_digest": digest, "target_identity": plugin.identity]
        if let recommendation = params["recommendation"], let object = try? JSONSerialization.jsonObject(with: Data(recommendation.utf8)) {
            base["recommendation"] = object
            base["recommendation_source"] = "issued_advice"
        }
        guard checked.allSatisfy({ ["change", "unchanged"].contains($0.status) }) else {
            for index in rows.indices where checked[index].status == "change" { rows[index]["status"] = "not_attempted" }
            base["entries"] = rows
            return batchFailure(operation, .invalidParams, "nothing was written: " + checked.filter { !["change", "unchanged"].contains($0.status) }
                .map { "\($0.param): \($0.detail ?? $0.status)" }.joined(separator: "; "), written: false, extras: base)
        }

        let compressor = identity == OSCParameterTable.compressor
        let original = compressor ? Self.circuit(before) : nil
        guard !compressor || original != nil else {
            return refuse(operation, "the Compressor circuit could not be identified")
        }
        var record = AppliedParameters(digest: digest, target: target, originalCircuit: original, written: [], response: "{}", succeeded: false, before: before, plugin: identity)
        applied[key] = record
        var now = before
        var failure: String?
        var unknownOutcome = false
        // Execute the circuit first while keeping request indices in the caller's order.
        let ordered = checked.filter(\.isType) + checked.filter { !$0.isType }
        for row in ordered {
            let index = row.index
            guard let was = row.value, let wanted = row.wanted, let control = was.control, let display = was.display else { continue }
            if failure != nil { rows[index]["status"] = "not_attempted"; continue }
            if row.status == "unchanged", now.contains(was) { continue }
            if listStopped { failure = "the call was cancelled"; rows[index]["status"] = "not_attempted"; continue }
            // What a new type shows for this parameter is where this write starts from.
            guard let current = now.first(where: { $0.name == was.name && $0.position == was.position }) else {
                failure = "\(was.name) is not shown after the type changed"; rows[index]["status"] = "rejected"; continue
            }
            guard current == was else {
                failure = "the circuit change also moved \(was.name)"; rows[index]["status"] = "rejected"; continue
            }
            guard await circuitHolds(compressor ? Self.circuit(now) : nil),
                  let shown = await slotNow(current.location, name: current.name) else {
                failure = "\(was.name) could not be read right before the write"; rows[index]["status"] = "rejected"; continue
            }
            guard await stillFocused(plugin), !listStopped else {
                failure = "the call was cancelled or lost its target"; rows[index]["status"] = "not_attempted"; continue
            }
            guard shown.display == current.display, shown.control == current.control else {
                failure = "\(was.name) was changed by something else: \(current.display ?? "?") became \(shown.display)"
                rows[index]["status"] = "rejected"; rows[index]["observed_after"] = shown.display; continue
            }
            if wanted.holds(shown.control, shown.display) { rows[index]["status"] = "unchanged"; continue }
            rows[index]["write_attempted"] = true
            record.written.append(.init(param: row.param, position: was.position, name: was.name,
                                        before: .init(control: control, display: display), after: wanted, relinquished: true))
            applied[key] = record
            switch await writeSlot(current.location.slot, wanted, retryIfUnchanged: (plugin, current)) {
            case .notSent(let why):
                record.written.removeLast()
                applied[key] = record
                failure = why; rows[index]["status"] = "not_attempted"; rows[index]["write_attempted"] = false
            case .unknown(let why):
                failure = why; unknownOutcome = true; rows[index]["status"] = "unknown"
            case .shown(let held, let text):
                rows[index]["observed_after"] = text
                rows[index]["control_after"] = held
                record.written[record.written.count - 1] = .init(param: row.param, position: was.position, name: was.name,
                    before: .init(control: control, display: display), after: .init(control: held, display: text))
                applied[key] = record
                if wanted.holds(held, text) { rows[index]["status"] = "applied" } else {
                    rows[index]["status"] = "rejected"
                    failure = "\(was.name) shows \(text)" + (wanted.text.map { " instead of \($0)" } ?? " (control \(held))")
                }
            }
            // A new type can show other names and values: read them before anything is written under it.
            if row.isType, failure == nil {
                guard let after = await verifiedSurfaceAfterWrites(plugin), let type = Self.circuit(after),
                      let held = type.control, let text = type.display, wanted.holds(held, text) else {
                    failure = "the new circuit could not be confirmed"; rows[index]["status"] = "unknown"; continue
                }
                now = after
            }
        }
        // The whole plug-in once more: what was asked for holds, and nothing else moved.
        let after = await verifiedSurfaceAfterWrites(plugin)
        if listStopped, failure == nil { failure = "the call was cancelled" }
        if failure == nil, let after {
            if compressor, Self.circuit(after) != Self.circuit(now) { failure = "the Compressor circuit changed" }
            for (index, row) in checked.enumerated() {
                guard let was = row.value, let wanted = row.wanted,
                      let value = after.first(where: { $0.position == was.position && $0.name == was.name }),
                      let held = value.control, let text = value.display, wanted.holds(held, text) else {
                    failure = "\(row.param) does not hold the requested value at the end"; rows[index]["status"] = "unknown"; continue
                }
                rows[index]["observed_after"] = text
                rows[index]["control_after"] = held
            }
        }
        if after == nil {
            failure = failure ?? "the pages could not be read after the writes"
            unknownOutcome = true
            for index in rows.indices where ["applied", "unchanged"].contains(rows[index]["status"] as? String ?? "") {
                rows[index]["status"] = "unknown"
            }
        }
        base["entries"] = rows
        let requested = failure == nil ? Set(checked.compactMap { $0.value?.position }) : Set(record.written.map(\.position))
        if let after {
            let collateral = Self.alsoChanged(before, after, except: requested)
            let unread = Self.unreadPeers(before, after, except: requested)
            if !unread.isEmpty { base["unread_peers"] = unread }
            base["also_changed"] = collateral
            if !collateral.isEmpty, failure == nil { failure = "unrequested parameters changed during the list" }
        }
        base["written_count"] = record.written.count

        guard let failure else {
            var extras = stateAExtras(operation, identity: plugin.identity, extras: base)
            extras["write_attempted"] = !record.written.isEmpty
            extras["undo"] = record.written.isEmpty ? NSNull() : ["command": "undo_parameters_verified", "idempotency_key": key] as Any
            let message = base["unread_peers"] == nil ? HonestContract.encodeV2StateA(extras: extras)
                : HonestContract.encodeV2StateB(reason: .readbackUnavailable, extras: extras)
            record.response = message; record.succeeded = true; applied[key] = record
            return .success(message)
        }
        // Only what this call wrote goes back, and only where it is still there.
        var restoration = record.written.isEmpty ? (outcome: "nothing_written", rows: [[String: Any]]()) : await restore(record.written, plugin, original: record.originalCircuit, before: record.before)
        if restoration.outcome == "fully_restored" {
            if after == nil || base["unread_peers"] != nil { restoration.outcome = "outcome_unknown" }
            else if let changed = base["also_changed"] as? [[String: Any]], !changed.isEmpty {
                restoration.outcome = "partially_restored"
            }
        }
        base["restoration"] = ["outcome": restoration.outcome, "entries": restoration.rows]
        let settled = ["nothing_written", "fully_restored"].contains(restoration.outcome)
        if settled { record.written = [] } else { record.releaseSettledRows(restoration.rows) }
        let result = batchFailure(operation, unknownOutcome || !settled ? .readbackUnavailable : .readbackMismatch, failure,
                                  written: !record.written.isEmpty || restoration.outcome != "nothing_written", extras: base, settled: settled)
        record.response = result.message; applied[key] = record
        return result
    }

    // #306 uses this engine's target, digest, replay ledger and inverse records.
    // One qualified row means an uncertain action must stop without compensation.
    static func usesMeasuredControl(_ requests: [[String: Any]]) -> Bool {
        requests.contains { row in
            guard let ref = row["param"] as? String else { return false }
            return MeasuredControl.table.contains { ref.hasPrefix($0.prefix) }
        }
    }

    static func measuredChange(_ row: [String: Any], control: MeasuredControl) -> (ref: String, value: Double, expected: Double?)? {
        guard row.keys.allSatisfy({ ["param", "unit", "value", "expected_before"].contains($0) }),
              let ref = row["param"] as? String, ref.hasPrefix(control.prefix), row["unit"] as? String == control.unit,
              let value = JSONInspector.number(of: row["value"] ?? NSNull()), control.raw(value) != nil
        else { return nil }
        if let prior = row["expected_before"] {
            guard let number = JSONInspector.number(of: prior), control.raw(number) != nil else { return nil }
            return (ref, value, number)
        }
        return (ref, value, nil)
    }

    private func measuredWrite(_ params: [String: String], control: MeasuredControl, ref: String, value: Double, expected: Double?) async -> ChannelResult {
        var scalar = params
        scalar["param"] = ref
        scalar["unit"] = control.unit
        scalar["value"] = String(value)
        scalar["expected_control_value"] = expected.map { String($0) }
        let path = await host.frontDocumentPath()
        guard !listStopped, !Task.isCancelled, AccessibilityChannel.pluginOperationIsCurrent() else {
            return refuse("logic_plugins.set_param_verified", "batch cancelled")
        }
        return await AccessibilityChannel.defaultSetParamVerified(params: scalar, frontDocumentPath: { path })
    }

    static func measuredValue(_ saved: WantedValue, control: MeasuredControl) -> Double {
        control.value(Int((saved.control * Double(control.maximum)).rounded()))
    }

    static func measuredReceipt(_ result: ChannelResult, control: MeasuredControl, ref: String, value: Double)
        -> (before: Double, item: WrittenParameter, identity: [String: Any], unread: [Int], evidence: String)? {
        guard result.isSuccess,
              let body = try? JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any],
              body["build_fingerprint"] as? String == control.build, body["unit"] as? String == control.unit,
              body["param"] as? String == ref, JSONInspector.number(of: body["observed"] ?? NSNull()) == value,
              let identity = body["target_identity"] as? [String: Any],
              let before = JSONInspector.number(of: body["before"] ?? NSNull()),
              let start = control.raw(before), let end = control.raw(value),
              body["write_attempted"] as? Bool == (before != value),
              let evidence = body["build_evidence"] as? String,
              [control.buildEvidence, control.mappedBuildEvidence].contains(evidence) else { return nil }
        let item = WrittenParameter(param: ref, position: control.index + 1, name: control.name,
                                    before: .init(control: Double(start) / Double(control.maximum), display: control.display(before)),
                                    after: .init(control: Double(end) / Double(control.maximum), display: control.display(value)))
        return (before, item, identity, body["unread_peer_rows"] as? [Int] ?? [], evidence)
    }

    private static func measuredFailure(_ operation: String, _ result: ChannelResult) -> ChannelResult {
        let body = try? JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any]
        let attempted = result.isSuccess || body?["write_attempted"] as? Bool != false
        return .error(HonestContract.encodeV2StateC(error: .readbackUnavailable, extras: [
            "operation": operation, "write_attempted": attempted, "safe_to_retry": false, "fallback_unsafe": true,
            "restoration": ["outcome": attempted ? "outcome_unknown" : "nothing_written"],
            "detail": body?["what_was_observed"] as? String ?? "no verified Controls receipt"]))
    }

    private static func unreadPeers(_ before: [SurfaceValue], _ after: [SurfaceValue], except requested: Set<Int>) -> [[String: Any]] {
        before.compactMap { was in
            guard !requested.contains(was.position),
                  let now = after.first(where: { $0.position == was.position && $0.name == was.name }),
                  was.control == nil || was.display == nil || now.control == nil || now.display == nil else { return nil }
            return ["param": was.name, "position": was.position, "status": "unread",
                    "detail": "OSC did not supply both control and display for the before/after comparison"]
        }
    }

    static func alsoChanged(_ before: [SurfaceValue], _ after: [SurfaceValue], except requested: Set<Int>) -> [[String: Any]] {
        var changes: [[String: Any]] = before.compactMap { was in
            guard !requested.contains(was.position) else { return nil }
            guard let now = after.first(where: { $0.position == was.position && $0.name == was.name }) else {
                return ["param": was.name, "before": was.display ?? NSNull(), "after": NSNull()]
            }
            guard was.control != nil, was.display != nil, now.control != nil, now.display != nil else { return nil }
            if now.display == was.display, now.control == was.control { return nil }
            return ["param": was.name, "position": was.position, "before": was.display ?? NSNull(), "after": now.display ?? NSNull(),
                    "control_before": was.control.map { $0 as Any } ?? NSNull(), "control_after": now.control.map { $0 as Any } ?? NSNull()]
        }
        for value in after where !before.contains(where: { $0.position == value.position && $0.name == value.name }) {
            changes.append(["param": value.name, "position": value.position, "before": NSNull(), "after": value.display ?? NSNull()])
        }
        return changes
    }

    private static let appliedTargetFields = ["project_epoch", "project_expected_path", "track", "expected_track_name", "insert", "plugin"]

    private static func appliedTarget(_ params: [String: String]) -> [String] {
        appliedTargetFields.map { params[$0] ?? "" }
    }

    // MARK: - Put back

    /// Puts written parameters back to their values before, the type first. A value that is neither what was
    /// written nor what was there before belongs to somebody else and stays.
    func restore(_ written: [WrittenParameter], _ plugin: FocusedPlugin, original: SurfaceValue?, before: [SurfaceValue], explicit: Bool = false) async -> (outcome: String, rows: [[String: Any]]) {
        var rows: [[String: Any]] = [], undone = 0, unknown = 0
        let isType: (WrittenParameter) -> Bool = {
            OSCParameterTable.entry(plugin: plugin.target.identity, surfaceName: $0.name)?.key == OSCParameterTable.typeKey
        }
        guard var values = await verifiedSurfaceAfterWrites(plugin) else {
            return ("outcome_unknown", written.map { ["param": $0.param, "status": "unknown"] })
        }
        let baseline = values
        var changedPeers = false
        for item in written.filter(isType) + written.filter({ !isType($0) }) {
            var row: [String: Any] = ["param": item.param, "position": item.position, "before": item.before.display ?? NSNull(), "written": item.after.display ?? NSNull()]
            defer {
                if row["status"] as? String == "restored" { row["released"] = true }
                rows.append(row)
            }
            if explicit && listStopped { row["status"] = "not_attempted"; continue }
            if !isType(item), let original {
                guard Self.circuit(values) == original, await circuitHolds(original) else {
                    row["status"] = "unknown"; unknown += 1; continue
                }
            }
            guard let value = values.first(where: { $0.position == item.position && $0.name == item.name }),
                  let shown = await slotNow(value.location, name: value.name), await stillFocused(plugin) else {
                row["status"] = "unknown"; unknown += 1; continue
            }
            row["observed"] = shown.display
            if item.before.control == shown.control, item.before.display == shown.display { row["status"] = "restored"; undone += 1; continue }
            guard item.owns(shown.control, shown.display) else {
                if item.relinquished, item.after.holds(shown.control, shown.display) {
                    row["status"] = "unknown"; unknown += 1
                } else { row["status"] = "changed_by_others" }
                continue
            }
            if explicit && listStopped { row["status"] = "not_attempted"; continue }
            row["write_attempted"] = true
            switch await writeSlot(value.location.slot, item.before, retryIfUnchanged: (plugin, value), cleanup: !explicit) {
            case .notSent(let why):
                row["write_attempted"] = false; row["status"] = "unknown"; row["detail"] = why; unknown += 1
            case .shown(let held, let text):
                row["observed"] = text
                if item.before.control == held, item.before.display == text { row["status"] = "restored"; undone += 1 } else { row["status"] = "failed" }
            case .unknown(let why):
                row["status"] = "unknown"; row["detail"] = why; unknown += 1
            }
            if isType(item) {
                guard let again = await verifiedSurfaceAfterWrites(plugin) else { values = []; continue }
                values = again
            }
        }
        // Read once more: each one restored still shows its value from before.
        if let last = await verifiedSurfaceAfterWrites(plugin), original == nil || Self.circuit(last) == original {
            let attempted = rows.compactMap { row -> Int? in
                row["write_attempted"] as? Bool == true ? row["position"] as? Int : nil
            }
            // A later undo cannot adopt an intervening edit as its starting value.
            let owned = Set(written.map(\.position))
            let unread = Self.unreadPeers(before, last, except: owned)
            let unreadPositions = Set(unread.compactMap { $0["position"] as? Int })
            let missing = unread + Self.unreadPeers(baseline, last, except: owned.union(unreadPositions))
            rows += missing
            unknown += missing.count
            let peers = Self.alsoChanged(before, last, except: owned)
            changedPeers = !peers.isEmpty
            rows += peers.map { $0.merging(["status": "also_changed"]) { _, value in value } }
            let reported = Set(peers.compactMap { $0["position"] as? Int })
            let collateral = Self.alsoChanged(baseline, last, except: Set(attempted).union(reported))
            if !collateral.isEmpty {
                rows += collateral.map { $0.merging(["status": "also_changed"]) { _, value in value } }
                unknown += 1
            }
            for (index, item) in (written.filter(isType) + written.filter({ !isType($0) })).enumerated() where rows[index]["status"] as? String == "restored" {
                guard let value = last.first(where: { $0.position == item.position && $0.name == item.name }),
                      let control = value.control, let display = value.display, item.before.control == control, item.before.display == display else {
                    rows[index]["status"] = "unknown"; undone -= 1; unknown += 1; continue
                }
            }
        } else {
            for index in rows.indices where rows[index]["status"] as? String == "restored" { rows[index]["status"] = "unknown" }
            return ("outcome_unknown", rows)
        }
        if unknown > 0 { return ("outcome_unknown", rows) }
        if undone == written.count && !changedPeers { return ("fully_restored", rows) }
        return (undone > 0 ? "partially_restored" : "restoration_failed", rows)
    }

    func undoParameters(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.undo_parameters_verified"
        guard let key = params["idempotency_key"], var record = applied[key] else {
            return batchFailure(operation, .invalidParams, "this server has applied no list under that idempotency_key; the record ends with the server",
                                written: false, extras: [:])
        }
        let target = Self.appliedTarget(params)
        guard record.target == target else {
            let differences = target.indices.filter { record.target[$0] != target[$0] }.map { Self.appliedTargetFields[$0] }
            return batchFailure(operation, .staleTargetReference, "that list was applied to another insert or project",
                                written: false, extras: ["target_mismatch_fields": differences])
        }
        if let control = record.measuredControl {
            guard record.succeeded, !listStopped else {
                return batchFailure(operation, .readbackUnavailable, "no verified Controls inverse", written: false, extras: [:])
            }
            guard let item = record.written.first else {
                return .success(HonestContract.encodeV2StateA(extras: [
                    "operation": operation, "idempotency_key": key, "no_op": true, "write_attempted": false,
                    "restoration": ["outcome": "nothing_to_undo"]]))
            }
            let original = Self.measuredValue(item.before, control: control)
            let expected = Self.measuredValue(item.after, control: control)
            let result = await measuredWrite(params, control: control, ref: item.param, value: original, expected: expected)
            guard result.isSuccess, let receipt = Self.measuredReceipt(result, control: control, ref: item.param, value: original),
                  receipt.before == expected else { return Self.measuredFailure(operation, result) }
            record.written = []
            record.undoBinding = nil
            applied[key] = record
            return .success(HonestContract.encodeV2StateA(extras: [
                "operation": operation, "idempotency_key": key, "write_attempted": true,
                "build_evidence": receipt.evidence, "unread_peer_rows": receipt.unread,
                "unread_peer_reason": receipt.unread.isEmpty ? NSNull() : "AXValue unavailable" as Any,
                "target_identity": receipt.identity, "provider": "controls_view_ax",
                "restoration": ["outcome": "fully_restored", "entries": [
                    ["param": item.param, "status": "restored", "observed": original] as [String: Any]] ] as [String: Any]]))
        }
        let plugin: FocusedPlugin
        switch await focus(operation, params, write: true) {
        case .refused(let result): return result
        case .focused(let focused): plugin = focused
        }
        guard record.plugin == plugin.target.identity else {
            return batchFailure(operation, .staleTargetReference, "that list was applied to \(record.plugin); the insert now holds \(plugin.target.identity)",
                                written: false, extras: ["target_mismatch_fields": ["plugin"]])
        }
        guard !record.written.isEmpty else {
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: plugin.identity, extras: [
                "idempotency_key": key, "restoration": ["outcome": "nothing_to_undo", "entries": []] as [String: Any],
                "no_op": true, "write_attempted": false])))
        }
        let restoration = await restore(record.written, plugin, original: record.originalCircuit, before: record.before, explicit: true)
        let extras: [String: Any] = ["idempotency_key": key, "restoration": ["outcome": restoration.outcome, "entries": restoration.rows]]
        let attempted = restoration.rows.contains { $0["write_attempted"] as? Bool == true }
        guard restoration.outcome == "fully_restored" else {
            record.releaseSettledRows(restoration.rows)
            applied[key] = record
            let unread = restoration.rows.filter { $0["status"] as? String == "unread" }
            if !unread.isEmpty, restoration.rows.allSatisfy({ ["restored", "unread"].contains($0["status"] as? String ?? "") }) {
                var partial = stateAExtras(operation, identity: plugin.identity, extras: extras)
                partial["write_attempted"] = attempted
                partial["unread_peers"] = unread
                return .success(HonestContract.encodeV2StateB(reason: .readbackUnavailable, extras: partial))
            }
            return batchFailure(operation, restoration.outcome == "outcome_unknown" ? .readbackUnavailable : .readbackMismatch,
                                "not every parameter shows its value from before; see restoration", written: attempted,
                                extras: extras.merging(["target_identity": plugin.identity]) { a, _ in a })
        }
        record.written = []
        applied[key] = record
        var done = stateAExtras(operation, identity: plugin.identity, extras: extras)
        done["write_attempted"] = attempted
        return .success(HonestContract.encodeV2StateA(extras: done))
    }

    /// `settled`: Logic is proved to be as it was before the call.
    private func batchFailure(_ operation: String, _ error: HonestContract.FailureError, _ detail: String, written: Bool,
                              extras: [String: Any], settled: Bool? = nil) -> ChannelResult {
        var fields = extras
        fields["operation"] = operation
        fields["channel"] = ChannelID.osc.rawValue
        fields["write_attempted"] = written
        fields["hint"] = detail
        if written, settled != true { fields["fallback_unsafe"] = true; fields["safe_to_retry"] = false }
        return .error(HonestContract.encodeV2StateC(error: error, extras: fields))
    }
}
