@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #2048 findings 2 and 3: a software instrument track's Mixer strip with its MIDI Effects row shown or hidden,
// and its instrument slot loaded or empty. Frames, descriptions and Help are those of Logic Pro 13.0.1 (en)
// read by Scripts/livekit/probe_2048_strips.py on a new software instrument track (E-Piano, "Deluxe Classic");
// Logic lists the children bottom-up. The French Help is Apple's QuickHelp row INS_013_InstrumentSlot.
// No AX element is read from a running Logic.

private let x: CGFloat = 551
private let width: CGFloat = 66
private let audioHelp = "Audio Effect slot. Insert an audio effect. Click an occupied slot to open the plug-in. "
    + "Use effects to alter signals in real time. "
private let midiHelp = "MIDI Effect slot. Insert a MIDI effect. Click an occupied slot to open the plug-in. "
private let instrumentHelpEnglish = "Instrument slot. Insert an instrument plug-in. Click an occupied slot to open the "
    + "plug-in. You can play or record instruments in real time using Musical Typing. "
private let instrumentHelpFrench = "Slot d’instrument\u{00A0}. insérez un module d’instrument. Cliquez sur un slot occupé pour "
    + "ouvrir le module. Vous pouvez lire ou enregistrer des instruments en temps réel à l’aide de la Saisie musicale. "

/// Italian Logic 13.0.1 on the same strip: these words, the same frames, no Help.
private let italianWords = ["group": "gruppo", "Stereo Out": "Uscita stereo", "send button": "pulsante invia",
                            "audio plug-in": "plugin audio", "insert bar": "barra di inserimento",
                            "Instrument": "Strumento", "MIDI plug-in": "Plugin MIDI", "channel mode": "modalità canale",
                            "Input 1": "Ingresso 1"]

private struct InstrumentStrip {
    enum Instrument { case loaded, empty(help: String), absent }

    let b = FakeAXRuntimeBuilder()
    var children: [AXUIElement] = []
    var instrument: AXUIElement?
    var compressor: AXUIElement?
    var empties: [AXUIElement] = []
    private var next = 20480
    private let italian: Bool

    init(midiRow: Bool, instrument kind: Instrument, compressor withCompressor: Bool, inputRow: Bool = false,
         eqRow: Bool = true, instrumentRow: Bool = true, italian: Bool = false) {
        self.italian = italian
        var rows: [AXUIElement] = []
        if italian {
            let group = button("group", y: 664, height: 20)
            b.setAttribute(group, kAXRoleAttribute as String, kAXPopUpButtonRole as String)
            rows.append(group)
        }
        rows.append(button("Stereo Out", y: 637, help: "Output slot. Click and hold to choose the output. "))
        rows.append(button("send button", y: 610, width: 48, help: "Send slot. Route the signal to an aux channel strip. "))
        rows.append(button("audio plug-in", y: 570, height: 11, help: audioHelp))
        // Without the Compressor the three full rows start at 507; with it the first is the Compressor.
        for y: CGFloat in withCompressor ? [549, 528] : [549, 528, 507] {
            let empty = button("audio plug-in", y: y, help: audioHelp)
            empties.append(empty)
            rows.append(empty)
        }
        if withCompressor {
            // Measured: below a loaded instrument the Compressor has its insert bar (507, 1 px) and starts at 508,
            // 20 px high; below an empty instrument slot it has none and takes the whole row at 507.
            if case .empty = kind {
                compressor = slotGroup("Compressor", y: 507, height: 22)
            } else {
                rows.append(button("insert bar", y: 507, height: 1))
                compressor = slotGroup("Compressor", y: 508, height: 20)
            }
            rows.append(compressor!)
        }
        switch kind {
        case .loaded:
            let group = slotGroup("E-Piano", y: 479, height: 22)
            instrument = group
            rows.append(group)
        case .empty(let help):
            let empty = button("Instrument", y: 479, help: help)
            instrument = empty
            rows.append(empty)
        case .absent:
            break
        }
        if inputRow {
            rows.append(button("channel mode", y: 479, width: 20))
            rows.append(button("Input 1", y: 479, help: "Input slot. Choose the channel strip input source. "))
        }
        // Measured with the Input / Instrument row hidden: the MIDI effect slot drops into its place.
        let lift: CGFloat = instrumentRow ? 0 : 28
        if midiRow { rows.append(button("MIDI plug-in", y: 451 + lift, help: midiHelp)) }
        if eqRow {
            rows.append(button("EQ", y: (midiRow ? 415 : 444) + lift, x: 552, height: 29, width: 64,
                               help: "EQ display. Click to add a Channel EQ. "))
        }
        children = rows
    }

    private mutating func id() -> Int { next += 1; return next }

    private mutating func button(_ description: String, y: CGFloat, x left: CGFloat = x, height: CGFloat = 22,
                                 width w: CGFloat = width, help: String? = nil) -> AXUIElement {
        let el = b.element(id())
        b.setAttribute(el, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(el, kAXDescriptionAttribute as String,
                       italian ? italianWords[description] ?? description : description)
        if let help, !italian { b.setAttribute(el, kAXHelpAttribute as String, help) }
        b.setAttribute(el, kAXPositionAttribute as String, axPoint(left, y))
        b.setAttribute(el, kAXSizeAttribute as String, axSize(w, height))
        return el
    }

    private mutating func slotGroup(_ name: String, y: CGFloat, height: CGFloat) -> AXUIElement {
        let group = b.element(id())
        b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(group, kAXDescriptionAttribute as String, name)
        b.setAttribute(group, kAXPositionAttribute as String, axPoint(x, y))
        b.setAttribute(group, kAXSizeAttribute as String, axSize(width, height))
        var parts: [AXUIElement] = []
        for (role, label) in [(kAXCheckBoxRole, "bypass"), (kAXButtonRole, "open"), (kAXButtonRole, "list")] {
            let part = b.element(id())
            b.setAttribute(part, kAXRoleAttribute as String, role as String)
            b.setAttribute(part, kAXDescriptionAttribute as String, label)
            if role == kAXCheckBoxRole { b.setAttribute(part, kAXValueAttribute as String, 0) }
            parts.append(part)
        }
        b.setChildren(group, parts)
        return group
    }

    func slots() -> [AXLogicProElements.PluginInsertSlot] {
        AXLogicProElements.audioPluginInsertSlots(children: children, runtime: b.makeAXRuntime())
    }
}

private func expectInserts(_ strip: InstrumentStrip, compressor: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    let read = strip.slots()
    #expect(!read.contains { $0.readStatus == .unclassified }, sourceLocation: sourceLocation)
    #expect(read.count == 3, sourceLocation: sourceLocation)
    #expect(read.map(\.index) == [0, 1, 2], sourceLocation: sourceLocation)
    if let instrument = strip.instrument {
        #expect(!read.contains { CFEqual($0.element, instrument) }, "the instrument slot is no insert", sourceLocation: sourceLocation)
    }
    if compressor, let group = strip.compressor, let first = read.first {
        #expect(CFEqual(first.element, group), sourceLocation: sourceLocation)
        #expect(first.name == "Compressor" && first.readStatus == .occupiedReadable, sourceLocation: sourceLocation)
        let restEmpty = read.dropFirst().allSatisfy { $0.isEmpty }
        #expect(restEmpty, sourceLocation: sourceLocation)
    } else {
        let allEmpty = read.allSatisfy { $0.isEmpty }
        #expect(allEmpty, sourceLocation: sourceLocation)
    }
    #expect(strip.b.actionCalls.isEmpty, sourceLocation: sourceLocation)
}

@Test(arguments: [false, true])
func aLoadedInstrumentBesideTheMIDIEffectsRowIsNoInsert(compressor: Bool) {
    expectInserts(InstrumentStrip(midiRow: true, instrument: .loaded, compressor: compressor), compressor: compressor)
}

/// Finding 3, "loaded, row hidden": the instrument itself was taken for the plug-in in slot 0 (slot_occupied E-Piano).
@Test(arguments: [false, true])
func aLoadedInstrumentWithTheMIDIEffectsRowHiddenIsNoInsert(compressor: Bool) {
    expectInserts(InstrumentStrip(midiRow: false, instrument: .loaded, compressor: compressor), compressor: compressor)
}

/// Finding 3, "empty, row hidden": the empty instrument slot beside the new plug-in was counted as an empty insert
/// above it, so Logic's slot 0 read as slot 1.
@Test(arguments: [instrumentHelpEnglish, instrumentHelpFrench], [false, true])
func anEmptyInstrumentSlotWithTheMIDIEffectsRowHiddenIsNoInsert(help: String, compressor: Bool) {
    expectInserts(InstrumentStrip(midiRow: false, instrument: .empty(help: help), compressor: compressor), compressor: compressor)
}

/// Findings 2 and 3, "empty, row shown": every slot of the strip was unclassified, so insert_plugin refused and
/// remove_aux_bus_verified took each slot for a plug-in whose name did not read (side_chain_unread).
@Test(arguments: [instrumentHelpEnglish, instrumentHelpFrench], [false, true])
func anEmptyInstrumentSlotBesideTheMIDIEffectsRowLeavesTheInsertsClassified(help: String, compressor: Bool) {
    let strip = InstrumentStrip(midiRow: true, instrument: .empty(help: help), compressor: compressor)
    expectInserts(strip, compressor: compressor)
    // What sideChainConsumers reads: no occupied slot without a name.
    #expect(!strip.slots().contains { $0.occupied && $0.name == nil })
}

/// The guard case of the live probe (13.0.1 en, MIDI Effects shown, Input / Instrument hidden): no instrument
/// slot is drawn, the top audio row sits right below the MIDI effect slot, and the Compressor there keeps its bar.
@Test(arguments: [false, true])
func withTheInstrumentRowHiddenTheTopAudioRowIsSlotZero(compressor: Bool) {
    expectInserts(InstrumentStrip(midiRow: true, instrument: .absent, compressor: compressor, instrumentRow: false),
                  compressor: compressor)
}

/// Italian, Portuguese and Traditional Chinese publish no Help: the same slots by their places. Every insert and
/// remove but the one with everything shown was refused there (element_not_found, inserts_unclassified).
@Test(arguments: [false, true], [false, true])
func withoutHelpTheInsertsReadTheSame(midiRow: Bool, compressor: Bool) {
    for kind in [InstrumentStrip.Instrument.loaded, .empty(help: "")] {
        expectInserts(InstrumentStrip(midiRow: midiRow, instrument: kind, compressor: compressor, italian: true),
                      compressor: compressor)
    }
}

@Test(arguments: [false, true])
func withoutHelpAHiddenInstrumentRowLeavesTheInserts(compressor: Bool) {
    expectInserts(InstrumentStrip(midiRow: true, instrument: .absent, compressor: compressor, instrumentRow: false,
                                  italian: true), compressor: compressor)
}

// What still cannot be told apart is refused.

@Test func aPlugInWithoutItsBarAndNoInstrumentRowIsRefused() {
    var strip = InstrumentStrip(midiRow: true, instrument: .absent, compressor: true)
    strip.children.removeAll { AXHelpers.getDescription($0, runtime: strip.b.makeAXRuntime()) == "insert bar" }
    #expect(strip.slots().allSatisfy { $0.readStatus == .unclassified })
}

@Test func twoElementsInTheInstrumentRowAreRefused() {
    var strip = InstrumentStrip(midiRow: true, instrument: .loaded, compressor: true)
    let b = strip.b
    let twin = b.element(20479)
    b.setAttribute(twin, kAXRoleAttribute as String, kAXButtonRole as String)
    b.setAttribute(twin, kAXPositionAttribute as String, axPoint(x, 481))
    b.setAttribute(twin, kAXSizeAttribute as String, axSize(width, 22))
    strip.children.append(twin)
    #expect(strip.slots().allSatisfy { $0.readStatus == .unclassified })
}

@Test func aSlotAboveTheInstrumentRowIsRefused() {
    let strip = InstrumentStrip(midiRow: false, instrument: .empty(help: instrumentHelpEnglish), compressor: false)
    strip.b.setAttribute(strip.empties[2], kAXPositionAttribute as String, axPoint(x, 380))
    #expect(strip.slots().allSatisfy { $0.readStatus == .unclassified })
}

@Test func aBareGroupBelowAnInsertIsRefused() {
    let strip = InstrumentStrip(midiRow: true, instrument: .loaded, compressor: true)
    let b = strip.b
    // The instrument drawn below the Compressor: it is not where an instrument slot sits.
    b.setAttribute(strip.instrument!, kAXPositionAttribute as String, axPoint(x, 540))
    b.setAttribute(strip.empties[0], kAXPositionAttribute as String, axPoint(x, 600))
    #expect(strip.slots().allSatisfy { $0.readStatus == .unclassified })
}
