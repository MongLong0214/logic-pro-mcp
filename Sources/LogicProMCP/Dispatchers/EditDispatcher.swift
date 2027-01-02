import Foundation
import MCP

struct EditDispatcher: OperationTraceDispatching {
    // Keeps dispatcher cases auditable against the registry so fallback cannot bypass strict validation.
    static let handledCommands: Set<String> = OperationRegistry.commands(for: .logicEdit)

    private enum EditRoute {
        case regular(String)
        case unverifiedIsError(String)
    }

    private static let routedCommands: [String: EditRoute] = [
        "undo": .unverifiedIsError("edit.undo"),
        "redo": .unverifiedIsError("edit.redo"),
        "cut": .unverifiedIsError("edit.cut"),
        "copy": .unverifiedIsError("edit.copy"),
        "paste": .unverifiedIsError("edit.paste"),
        "delete": .unverifiedIsError("edit.delete"),
        "select_all": .unverifiedIsError("edit.select_all"),
        "split": .unverifiedIsError("edit.split"),
        "join": .unverifiedIsError("edit.join"),
        "bounce_in_place": .regular("edit.bounce_in_place"),
        "normalize": .regular("edit.normalize"),
        "toggle_step_input": .regular("edit.toggle_step_input"),
        // #575: the only region verb this tool carries. It is a SELECTION-relative edit, exactly
        // like cut/split/join above — the caller does not name a region, Logic's selection does —
        // and it routes to the region channel rather than to an `edit.*` operation. Unverified is
        // an error to the caller: the channel returns State A only when the same region it started
        // with landed on the playhead, and anything short of that is not a move to build on.
        "move_to_playhead": .unverifiedIsError("region.move_to_playhead"),
    ]

    /// A bound for the parameter only: a beat the bar does not have fails the playhead's own reading.
    static let maxChordBeat = 99
    static let chordQualities = AccessibilityChannel.ChordQuality.allCases.map(\.rawValue)

    static let validQuantizeGrids = [
        "1/1", "1/2", "1/4", "1/8", "1/16", "1/32", "1/64", "1/4T", "1/8T", "1/16T",
    ]

    static let tool = Tool(
        name: "logic_edit",
        description: """
            Editing actions in Logic Pro. \
            Commands: undo, redo, cut, copy, paste, delete, select_all, \
            split, join, quantize, region_tempo, bounce_in_place, normalize, duplicate, toggle_step_input, \
            move_to_playhead, rename_region, create_region, write_chord, read_chords. \
            Params by command: \
            split -> {} with LOGIC_PRO_MCP_MIDI_SPLIT_PROJECT set, requires Split Learn and one selected MIDI region at a whole bar in that project; \
            region_tempo -> {} reads Flex and Smart Tempo on one selected audio region while stopped. Pass flex (boolean) or smart_tempo (displayed entry) with confirmed: true to change it and receive inverse parameters. quantize -> { value: String } ("1/4", "1/8", "1/16", etc.). The selected regions need to intersect the window. Each changed region takes one Undo. \
            duplicate -> { scope?: "selection" | "all_regions" } defaults to the selection. \
            all_regions requires all tracks and the timeline in view with hidden tracks shown. \
            Selects all regions if needed, then repeats once. A single copy must follow the original at the same length. Several copies return State B. \
            move_to_playhead -> {} moves the SELECTED region to the playhead and verifies it: \
            State A only when the same region (same name, same track) is selected after the move \
            and its start bar landed on the playhead within one bar; State B when the readback is \
            unavailable, when the region did not move, or when the selection changed underneath \
            the operation; \
            rename_region -> { track: Int (≥0), start_bar: Int (≥1), current_name: String, \
            name: String, replace_existing?: Bool (default false) } renames the one visible region that starts at start_bar on that track \
            and is currently named current_name. Changing the name requires replace_existing:true. Refused when no region or more \
            than one occupies that slot or its name differs; State A only when a fresh read of the \
            region shows the new name; \
            create_region -> { track: Int (≥0), track_name: String (its current name), start_bar: Int (≥1), name?: String } makes one empty MIDI region there with Create MIDI Region \
            in the shortcut menu of a software instrument track; Logic makes it one bar long and calls it after the track unless name is given. \
            Needs stopped transport; refused when that bar already has a region; \
            write_chord -> { bar: Int (≥1), beat?: Int (≥1, default 1), root: String (C, C#, Db … B), quality: major|minor|sus2|sus4|5|augmented|diminished, \
            extensions?: [String] (6, 7, maj7, 9, 11, 13, b5, #5, b9, #9, #11, b13), bass?: String, \
            replace_existing?: Bool (default false) } moves the playhead to that beat, shows the Chord Track if hidden \
            (and hides it again after), creates a chord there and sets root, type, extensions and bass in Logic's chord \
            editor. A chord already starting at that beat is refused before any write unless replace_existing is true. \
            State A only when the Chord Track reads back exactly the requested chord name at that beat, e.g. \
            "d major/f sharp"; otherwise State B with the observed name; \
            read_chords -> {} lists the visible chord groups on the Chord Track with start_bar, start_beat and name; \
            Most others -> {} (operate on current selection)
            """,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "command": .object([
                    "type": .string("string"),
                    "description": .string("Edit command to execute"),
                ]),
                "params": .object([
                    "type": .string("object"),
                    "description": .string("Command-specific parameters"),
                ]),
            ]),
            "required": .array([.string("command")]),
        ])
    )

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        midiSplitProject: String? = MIDIKeyCommandSplit.configuredProject
    ) async -> CallTool.Result {
        if command == "split", !params.isEmpty {
            return toolInvalidParamsResult("split takes no parameters")
        }
        if command == "split", let project = midiSplitProject {
            guard MIDIKeyCommandSplit.validProject(project) else {
                return toolInvalidParamsResult("LOGIC_PRO_MCP_MIDI_SPLIT_PROJECT must be an absolute .logicx path")
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await MIDIKeyCommandSplit.run(project: project, router: router)
            }
            return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)
        }
        switch command {
        case "undo", "redo", "cut", "copy", "paste", "delete", "select_all", "split", "join",
             "bounce_in_place", "normalize", "toggle_step_input", "move_to_playhead":
            guard let route = routedCommands[command] else {
                return toolTextResult("Internal edit route missing for \(command)", isError: true)
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await routeEditCommand(route, router: router, traceID: traceID)
            return await finalizeTrace(result, traceID: traceID)

        case "duplicate":
            // #1692: the scope is named. Omitted means the selection, which is what duplicate did.
            var scope = AccessibilityChannel.DuplicateScope.selection.rawValue
            if let supplied = params["scope"] {
                guard case .string(let raw) = supplied, AccessibilityChannel.DuplicateScope(rawValue: raw) != nil else {
                    return toolInvalidParamsResult("duplicate 'scope' must be \"selection\" or \"all_regions\"")
                }
                scope = raw
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "edit.duplicate", params: ["scope": scope])
            }
            return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)

        case "region_tempo":
            var request: [String: String] = [:]
            if !params.isEmpty {
                if let flex = params["flex"] {
                    guard case .bool(let value) = flex else { return toolInvalidParamsResult("flex must be a boolean.") }
                    request["flex"] = String(value)
                }
                if let entry = params["smart_tempo"] {
                    guard case .string(let title) = entry, !title.isEmpty else {
                        return toolInvalidParamsResult("smart_tempo must be a non-empty menu entry.")
                    }
                    request["smart_tempo"] = title
                }
                guard case .bool(true)? = params["confirmed"] else {
                    return toolInvalidParamsResult("confirmed must be true to change region tempo.")
                }
                guard request.count == 1 else {
                    return toolInvalidParamsResult("Pass exactly one of flex or smart_tempo.")
                }
                if let deletion = params["delete_flex_markers"] {
                    guard case .bool(let allowed) = deletion, request["smart_tempo"] != nil else {
                        return toolInvalidParamsResult("delete_flex_markers requires smart_tempo and must be a boolean.")
                    }
                    request["delete_flex_markers"] = String(allowed)
                }
                guard params.count == request.count + 1 else {
                    return toolInvalidParamsResult("Unknown region_tempo parameter.")
                }
                request["confirmed"] = "true"
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = toolTextResult(await router.route(operation: "edit.region_tempo", params: request))
            if result.structuredContent?.objectValue?["write_attempted"]?.boolValue == true {
                await recordClaimedWriteBoundary(traceID)
            }
            return await finalizeTrace(result, traceID: traceID)

        case "quantize":
            var requestedGrid: String?
            for key in ["value", "grid"] {
                guard let supplied = params[key] else { continue }
                guard case .string(let grid) = supplied, validQuantizeGrids.contains(grid) else {
                    return toolInvalidParamsResult(
                        "quantize '\(key)' must be a string naming one of \(validQuantizeGrids.joined(separator: ", "))"
                    )
                }
                if let requestedGrid, requestedGrid != grid {
                    return toolInvalidParamsResult("quantize 'value' and 'grid' must agree when both are supplied")
                }
                requestedGrid = grid
            }
            guard let value = requestedGrid else {
                return toolInvalidParamsResult("quantize requires explicit 'value' or 'grid'")
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "edit.quantize",
                    params: ["value": value]
                )
            }
            return await finalizeTrace(
                toolTextResultTreatingUnverifiedAsError(result),
                traceID: traceID
            )

        case "rename_region":
            guard case .int(let track)? = params["track"], track >= 0 else {
                return toolInvalidParamsResult("rename_region requires explicit 'track' (Int ≥ 0)")
            }
            guard case .int(let startBar)? = params["start_bar"], startBar >= 1 else {
                return toolInvalidParamsResult("rename_region requires explicit 'start_bar' (Int ≥ 1)")
            }
            guard case .string(let expected)? = params["current_name"], !expected.isEmpty else {
                return toolInvalidParamsResult("rename_region requires the region's current name as 'current_name'")
            }
            guard case .string(let name)? = params["name"], isRegionName(name) else {
                return toolInvalidParamsResult(
                    "rename_region 'name' must be 1-255 characters with no control characters")
            }
            guard case .bool(let replace) = params["replace_existing"] ?? .bool(false) else {
                return toolInvalidParamsResult("rename_region 'replace_existing' must be a literal boolean")
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "region.rename", params: [
                    "track": String(track), "start_bar": String(startBar),
                    "current_name": expected, "name": name, "replace_existing": replace ? "true" : "false",
                ])
            }
            return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)

        case "create_region":
            guard case .int(let track)? = params["track"], track >= 0 else {
                return toolInvalidParamsResult("create_region requires explicit 'track' (Int ≥ 0)")
            }
            guard case .string(let trackName)? = params["track_name"], !trackName.isEmpty else {
                return toolInvalidParamsResult("create_region requires the track's current name as 'track_name'")
            }
            guard case .int(let startBar)? = params["start_bar"], (1...TransportDispatcher.maxGotoBar).contains(startBar) else {
                return toolInvalidParamsResult("create_region requires 'start_bar' (Int in 1..\(TransportDispatcher.maxGotoBar))")
            }
            var request = ["track": String(track), "track_name": trackName, "start_bar": String(startBar)]
            if let supplied = params["name"] {
                guard case .string(let name) = supplied, isRegionName(name) else {
                    return toolInvalidParamsResult("create_region 'name' must be 1-255 characters with no control characters")
                }
                request["name"] = name
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) { [request] in
                await router.route(operation: "region.create", params: request)
            }
            return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)

        case "write_chord":
            guard let bar = intParamOrNil(params, "bar"), (1...TransportDispatcher.maxGotoBar).contains(bar) else {
                return toolInvalidParamsResult("write_chord requires 'bar' (Int in 1..\(TransportDispatcher.maxGotoBar))")
            }
            guard case .string(let root)? = params["root"], AccessibilityChannel.chordNoteIndex(root) != nil else {
                return toolInvalidParamsResult("write_chord requires 'root' naming a note: C, C#, Db, D … B")
            }
            guard case .string(let quality)? = params["quality"], Self.chordQualities.contains(quality) else {
                return toolInvalidParamsResult("write_chord requires 'quality': \(Self.chordQualities.joined(separator: ", "))")
            }
            var beat = 1
            if params["beat"] != nil {
                guard let supplied = intParamOrNil(params, "beat"), (1...Self.maxChordBeat).contains(supplied) else {
                    return toolInvalidParamsResult("write_chord 'beat' must be an Int in 1..\(Self.maxChordBeat)")
                }
                beat = supplied
            }
            var extensions: [String] = []
            if let supplied = params["extensions"] {
                guard case .array(let values) = supplied else {
                    return toolInvalidParamsResult("write_chord 'extensions' must be an array of strings")
                }
                for value in values {
                    guard case .string(let ext) = value, AccessibilityChannel.chordExtensionSymbols[ext] != nil,
                          !extensions.contains(ext) else {
                        return toolInvalidParamsResult("write_chord 'extensions' must be distinct values from "
                            + AccessibilityChannel.chordExtensionSymbols.keys.sorted().joined(separator: ", "))
                    }
                    extensions.append(ext)
                }
            }
            var bass = ""
            if let supplied = params["bass"] {
                guard case .string(let b) = supplied, AccessibilityChannel.chordNoteIndex(b) != nil else {
                    return toolInvalidParamsResult("write_chord 'bass' must name a note: C, C#, Db, D … B")
                }
                bass = b
            }
            var replace = false
            if let supplied = params["replace_existing"] {
                guard case .bool(let flag) = supplied else {
                    return toolInvalidParamsResult("write_chord 'replace_existing' must be a literal boolean")
                }
                replace = flag
            }
            let traceID = await startTraceIfEnabled(command: command)
            // The channel owns positioning, after occupancy checks and inside its cleanup scope.
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "chord.write", params: [
                    "bar": String(bar), "beat": String(beat), "root": root, "quality": quality,
                    "extensions": extensions.joined(separator: ","), "bass": bass,
                    "replace_existing": replace ? "true" : "false",
                ])
            }
            return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)

        case "read_chords":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "chord.read", params: [:])
            }
            return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)

        default:
            return Self.unhandledCommandResult(command, label: "edit")
        }
    }

    private static func isRegionName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 255
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func routeEditCommand(
        _ route: EditRoute,
        router: ChannelRouter,
        traceID: TraceID?
    ) async -> CallTool.Result {
        switch route {
        case .regular(let operation):
            return await withWriteBoundaryArmed(traceID) {
                await routedTextResult(router, operation: operation)
            }
        case .unverifiedIsError(let operation):
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: operation)
            }
            return toolTextResultTreatingUnverifiedAsError(result)
        }
    }
}
