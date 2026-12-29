@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// Each fixture belongs to one task. The injected AX callbacks are synchronous.
final class MIDILearnFixture: @unchecked Sendable {
    enum Fault: CaseIterable {
        case none, clearedOnDisarm, occupied, provisional, alreadyArmed, disabled, wrongButton, duplicateLearn
        case unreadable, selectionProvisional, armUnreadable
        case foreignRow, ignoredSelection, selectionConflict, armConflict, neverArmed
        case sheet, lostGate, replacedWindow, failedSend, wrongCC, timeout, staysArmed
        /// Logic's real order: Learn is disabled until a key-command row is selected.
        case enabledOnSelection
        /// Default install: the column already lists the MCU preset ("Click (+6)"); the learn lands
        /// as our CC label (`otherSurfaceLandsAsCC`) or as a higher count (`otherSurfaceCountGrows`),
        /// or not at all (`otherSurfaceUnchanged`).
        case otherSurfaceLandsAsCC, otherSurfaceCountGrows, otherSurfaceUnchanged
        /// Live 2026-12-19: the press reports failure and AXValue flips a few settles later.
        case pressFailsValueLate
        /// Live 2026-12-19 trace: arming deselects the command row and the column turns into the
        /// count with the new empty assignment ("Click (+6)" -> "8"); the CC lands
        /// (`liveArm`) or never does (`liveArmNoCC`).
        case liveArm, liveArmNoCC
        /// Logic rebuilds the outline row (new row and cell elements, same content) on arm.
        case rowReplacedOnArm
    }
    private var pendingValue: (settles: Int, value: Int)?
    private var preset: Bool {
        [.otherSurfaceLandsAsCC, .otherSurfaceCountGrows, .otherSurfaceUnchanged, .liveArm, .liveArmNoCC].contains(fault)
    }
    private var liveArm: Bool { fault == .liveArm || fault == .liveArmNoCC }
    let builder = FakeAXRuntimeBuilder()
    private let fault: Fault
    private var owned = true
    private var armed = false
    private(set) var presses = 0
    private(set) var sends: [[UInt8]] = []
    private(set) var selections = 0

    init(_ fault: Fault = .none) { self.fault = fault }

    func run(
        _ entry: MIDIKeyCommandBindingCatalog.Entry,
        channel: MIDIKeyCommandsChannel? = nil,
        changeSelectionDuringAuthorization: Bool = false,
        cancelOnArm: Bool = false, foreignOnArm: Bool = false, cancelAfterSend: Bool = false
    ) async -> MIDIKeyCommandSetup.LearnResult {
        let window = builder.element(1)
        let header = builder.element(2)
        let outline = builder.element(3)
        let row = builder.element(4)
        let command = builder.element(5)
        let assignment = builder.element(6)
        let learn = builder.element(7)
        let extra = builder.element(8)
        builder.setRole(window, kAXWindowRole as String)
        let group = builder.element(9)
        let nameCell = builder.element(10)
        let valueCell = builder.element(11)
        builder.setRole(group, kAXGroupRole as String)
        builder.setRole(nameCell, kAXCellRole as String)
        builder.setRole(valueCell, kAXCellRole as String)
        builder.setRole(header, kAXButtonRole as String)
        builder.setAttribute(header, kAXSubroleAttribute as String, "AXSortButton")
        builder.setAttribute(header, kAXTitleAttribute as String, "Control Surface")
        builder.setFrame(header, x: 500, y: 10, width: 180, height: 18)
        builder.setRole(outline, kAXOutlineRole as String)
        builder.setRole(row, kAXRowRole as String)
        builder.setRole(command, kAXStaticTextRole as String)
        builder.setAttribute(command, kAXValueAttribute as String, entry.commandName)
        builder.setFrame(command, x: 20, y: 100, width: 300, height: 18)
        builder.setRole(assignment, kAXStaticTextRole as String)
        builder.setFrame(assignment, x: 500, y: 100, width: 180, height: 18)
        builder.setAttribute(assignment, kAXValueAttribute as String,
                             preset ? "Click (+6)" : fault == .occupied ? "CC 40 (127)" : fault == .provisional ? "1" : fault == .unreadable ? "?" : "")
        builder.setAttribute(outline, kAXSelectedRowsAttribute as String, [AXUIElement]())
        builder.setRole(learn, kAXCheckBoxRole as String)
        builder.setAttribute(learn, kAXTitleAttribute as String,
                             fault == .wrongButton ? "Learn by Key Label" : "Learn New Assignment")
        builder.setAttribute(learn, kAXEnabledAttribute as String,
                             fault != .disabled && fault != .enabledOnSelection)
        builder.setAttribute(learn, kAXValueAttribute as String, fault == .alreadyArmed ? 1 : 0)
        builder.setChildren(window, [outline, learn])
        builder.setChildren(outline, [row, group])
        builder.setChildren(group, [header])
        builder.setChildren(nameCell, [command])
        builder.setChildren(valueCell, [assignment])
        builder.setChildren(row, [nameCell, valueCell])
        if fault == .foreignRow {
            builder.setRole(extra, kAXRowRole as String)
            builder.setChildren(outline, [row, extra, group])
            builder.setChildren(row, [nameCell])
            builder.setRole(builder.element(12), kAXCellRole as String)
            builder.setChildren(extra, [builder.element(12), valueCell])
        }
        if fault == .duplicateLearn {
            builder.setRole(extra, kAXCheckBoxRole as String)
            builder.setAttribute(extra, kAXTitleAttribute as String, "Learn New Assignment")
            builder.setChildren(window, [outline, learn, extra])
        }
        let ax = builder.makeAXRuntime(
            setAttributeHandler: { [self] element, key, value in
                guard CFEqual(element, outline), key == (kAXSelectedRowsAttribute as String) else { return false }
                selections += 1
                if fault != .ignoredSelection { builder.setAttribute(element, key, value) }
                if fault == .enabledOnSelection {
                    builder.setAttribute(learn, kAXEnabledAttribute as String, true)
                }
                if fault == .selectionProvisional {
                    builder.setAttribute(assignment, kAXValueAttribute as String, "1")
                }
                if fault == .selectionConflict {
                    builder.setAttribute(assignment, kAXValueAttribute as String, "CC 42 (127)")
                }
                return true
            },
            performActionHandler: { [self] element, action in
                guard CFEqual(element, learn), action == (kAXPressAction as String) else { return false }
                presses += 1
                if fault != .neverArmed && !(fault == .staysArmed && armed) { armed.toggle() }
                if fault == .pressFailsValueLate {
                    pendingValue = (3, armed ? 1 : 0)
                    if armed { builder.setAttribute(assignment, kAXValueAttribute as String, "1") }
                    return false
                }
                builder.setAttribute(learn, kAXValueAttribute as String, armed ? 1 : 0)
                if fault == .rowReplacedOnArm && armed {
                    let newRow = builder.element(20), newName = builder.element(21), newValue = builder.element(22)
                    builder.setRole(newRow, kAXRowRole as String)
                    builder.setRole(newName, kAXCellRole as String)
                    builder.setRole(newValue, kAXCellRole as String)
                    builder.setChildren(newName, [command])
                    builder.setChildren(newValue, [assignment])
                    builder.setChildren(newRow, [newName, newValue])
                    builder.setChildren(outline, [newRow, group])
                    builder.setAttribute(outline, kAXSelectedRowsAttribute as String, [AXUIElement]())
                    builder.setAttribute(assignment, kAXValueAttribute as String, "1")
                }
                if liveArm {
                    builder.setAttribute(outline, kAXSelectedRowsAttribute as String, [AXUIElement]())
                    builder.setAttribute(assignment, kAXValueAttribute as String, armed ? "8"
                        : fault == .liveArm && !sends.isEmpty ? "CC 98 (127) (+7)" : "Click (+6)")
                }
                if !armed && fault == .clearedOnDisarm {
                    builder.setAttribute(assignment, kAXValueAttribute as String, "")
                }
                if armed && fault == .none {
                    builder.setAttribute(assignment, kAXValueAttribute as String, "1")
                }
                if armed && fault == .armUnreadable {
                    builder.setAttribute(assignment, kAXValueAttribute as String, "?")
                }
                if fault == .armConflict {
                    builder.setAttribute(assignment, kAXValueAttribute as String, "CC 42 (127)")
                }
                if fault == .sheet {
                    builder.setRole(extra, kAXSheetRole as String)
                    builder.setChildren(window, [outline, learn, extra])
                }
                if fault == .lostGate { owned = false }
                if armed && foreignOnArm {
                    builder.setAttribute(outline, kAXSelectedRowsAttribute as String, [extra])
                }
                if armed && cancelOnArm { withUnsafeCurrentTask { $0?.cancel() } }
                return true
            }
        )
        return await MIDIKeyCommandLearnSession.run(entry: entry, runtime: .init(
            ax: ax,
            ownedWindow: { [self] in fault == .replacedWindow && presses > 0 ? extra : window },
            locale: { "en-US" },
            permitsMutation: { [self] in owned },
            send: { [self] bytes, stillArmed in
                if let channel {
                    try await channel.sendLearnValue(bytes, entry: entry, stillArmed: stillArmed) { [self] in
                        if changeSelectionDuringAuthorization {
                            builder.setAttribute(builder.element(3), kAXSelectedRowsAttribute as String, [builder.element(8)])
                        }
                        return true
                    }
                } else if !stillArmed() {
                    throw CancellationError()
                }
                sends.append(bytes)
                if cancelAfterSend { withUnsafeCurrentTask { $0?.cancel() } }
                if fault == .failedSend { throw CancellationError() }
                builder.setAttribute(assignment, kAXValueAttribute as String,
                                     liveArm ? "8" : preset ? "Click (+6)" : "1")
            },
            settle: { [self] in
                if let pending = pendingValue {
                    if pending.settles <= 1 {
                        builder.setAttribute(learn, kAXValueAttribute as String, pending.value)
                        pendingValue = nil
                    } else {
                        pendingValue = (pending.settles - 1, pending.value)
                    }
                }
                // A cleared-on-disarm row stays cleared: settling after the disarm must not
                // bring the learned label back.
                if !sends.isEmpty && fault != .timeout && !(fault == .clearedOnDisarm && !armed)
                    && !(liveArm && !armed) {
                    let landed: String
                    switch fault {
                    case .wrongCC: landed = "CC 97 (127)"
                    case .otherSurfaceLandsAsCC: landed = "CC 98 (127) (+6)"
                    case .otherSurfaceCountGrows: landed = "Click (+7)"
                    case .liveArm: landed = "CC 98 (127) (+7)"
                    case .liveArmNoCC: landed = "8"
                    case .otherSurfaceUnchanged: landed = "Click (+6)"
                    default: landed = "CC \(entry.cc) (127)"
                    }
                    builder.setAttribute(assignment, kAXValueAttribute as String, landed)
                }
            }
        ))
    }
}

@Suite struct MIDIKeyCommandLearnSessionTests {
    @Test(arguments: [MIDILearnFixture.Fault.provisional, .unreadable, .selectionProvisional, .armUnreadable])
    func uncertainLabelsAreNotBindingConflicts(fault: MIDILearnFixture.Fault) async throws {
        let fixture = MIDILearnFixture(fault)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        #expect(outcome == .failed(stage: "learn_readback", cleanupConfirmed: true,
                                   writeAttempted: fault == .armUnreadable))
        #expect(fixture.sends.isEmpty)
    }

    @Test func refusesOtherCatalogEntriesBeforeSelection() async throws {
        let fixture = MIDILearnFixture()
        let entry = try #require(MIDIKeyCommandBindingCatalog.checkEntries.first {
            $0.operation != "transport.toggle_metronome"
        })
        _ = await fixture.run(entry)
        #expect(fixture.selections == 0)
        #expect(fixture.presses == 0)
        #expect(fixture.sends.isEmpty)
    }

    @Test func sendsCatalogValueOnceAndDisarmsBeforeReturningProof() async throws {
        let fixture = MIDILearnFixture()
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let outcome = await fixture.run(entry)
        guard case .learnedAndObserved(let proof) = outcome else {
            Issue.record("Expected readback, got \(outcome)")
            return
        }
        #expect(proof.entry == entry)
        #expect(fixture.selections == 1)
        #expect(fixture.presses == 2)
        #expect(fixture.sends == [[0xBF, 98, 127]])
    }

    // Live 2026-12-19: Learn read AXEnabled=false with no selected row on every apply, so a
    // first-read enabled check refused before the row selection that enables it.
    @Test func learnDisabledBeforeSelectionIsEnabledBySelectingTheRow() async throws {
        let fixture = MIDILearnFixture(.enabledOnSelection)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        guard case .learnedAndObserved = outcome else {
            Issue.record("Expected readback, got \(outcome)")
            return
        }
        #expect(fixture.selections == 1)
        #expect(fixture.presses == 2)
        #expect(fixture.sends == [[0xBF, 98, 127]])
    }

    @Test(arguments: [MIDILearnFixture.Fault.otherSurfaceLandsAsCC, .liveArm, .rowReplacedOnArm])
    func learnsBesideAnotherSurfacesAssignments(fault: MIDILearnFixture.Fault) async throws {
        let fixture = MIDILearnFixture(fault)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        guard case .learnedAndObserved = outcome else {
            Issue.record("Expected readback for \(fault), got \(outcome)")
            return
        }
        #expect(fixture.selections == 1)
        #expect(fixture.presses == 2)
        #expect(fixture.sends == [[0xBF, 98, 127]])
    }

    @Test func aPressReportedFailedWhoseValueFlipsLateIsArmed() async throws {
        let fixture = MIDILearnFixture(.pressFailsValueLate)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        guard case .learnedAndObserved = outcome else {
            Issue.record("Expected readback, got \(outcome)")
            return
        }
        #expect(fixture.presses == 2)
        #expect(fixture.sends == [[0xBF, 98, 127]])
    }

    @Test func aValueThatNeverFlipsIsRefusedWithCleanupConfirmed() async throws {
        let fixture = MIDILearnFixture(.neverArmed)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        #expect(outcome == .failed(stage: "learn_arm", cleanupConfirmed: true, writeAttempted: true))
        #expect(fixture.presses == 1)
        #expect(fixture.sends.isEmpty)
    }

    // Arming alone adds an empty assignment, so a higher count is never our landing.
    @Test(arguments: [MIDILearnFixture.Fault.otherSurfaceUnchanged, .otherSurfaceCountGrows, .liveArmNoCC])
    func onlyOurCCLabelIsALanding(fault: MIDILearnFixture.Fault) async throws {
        let fixture = MIDILearnFixture(fault)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        #expect(outcome == .failed(stage: "learn_timeout", cleanupConfirmed: false, writeAttempted: true))
        #expect(fixture.presses == 2)
        #expect(fixture.sends == [[0xBF, 98, 127]])
    }

    @Test func learnStillDisabledAfterSelectionIsUnavailableWithoutAPress() async throws {
        let fixture = MIDILearnFixture(.disabled)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        #expect(outcome == .failed(stage: "learn_unavailable", cleanupConfirmed: false, writeAttempted: false))
        #expect(fixture.selections == 1)
        #expect(fixture.presses == 0)
        #expect(fixture.sends.isEmpty)
    }

    @Test(arguments: [false, true])
    func cancellationCleansOnlyOwnedLearn(afterSend: Bool) async throws {
        let fixture = MIDILearnFixture()
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let result = await Task {
            await fixture.run(entry, cancelOnArm: !afterSend, cancelAfterSend: afterSend)
        }.value
        guard case .failed(_, let cleaned, true) = result else {
            Issue.record("Cancelled Learn reported \(result)"); return
        }
        #expect(cleaned)
        #expect(fixture.presses == 2)
        #expect(fixture.sends.count == (afterSend ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func foreignSelectionNeverAuthorizesDisarm(cancel: Bool) async throws {
        let fixture = MIDILearnFixture()
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let result = await Task {
            await fixture.run(entry, cancelOnArm: cancel, foreignOnArm: true)
        }.value
        guard case .failed(_, false, true) = result else {
            Issue.record("Foreign Learn reported \(result)"); return
        }
        #expect(fixture.presses == 1)
        #expect(fixture.sends.isEmpty)
    }

    @Test(arguments: MIDILearnFixture.Fault.allCases.filter { ![.none, .enabledOnSelection, .otherSurfaceLandsAsCC, .pressFailsValueLate, .liveArm, .rowReplacedOnArm].contains($0) })
    func neverCertifiesAnUncertainWrite(fault: MIDILearnFixture.Fault) async throws {
        let fixture = MIDILearnFixture(fault)
        let outcome = await fixture.run(try #require(MIDIKeyCommandBindingCatalog.entries.first))
        if case .learnedAndObserved = outcome { Issue.record("Unexpected proof for \(fault)") }
        switch fault {
        case .wrongCC, .timeout, .failedSend, .staysArmed, .clearedOnDisarm, .otherSurfaceUnchanged,
             .otherSurfaceCountGrows, .liveArmNoCC:
            #expect(fixture.sends == [[0xBF, 98, 127]])
            #expect(fixture.presses == 2)
        case .sheet, .lostGate, .replacedWindow, .neverArmed:
            #expect(fixture.sends.isEmpty)
            #expect(fixture.presses == 1)
        case .armConflict, .armUnreadable:
            #expect(fixture.sends.isEmpty)
            #expect(fixture.presses == 2)
        default:
            #expect(fixture.sends.isEmpty)
            #expect(fixture.presses == 0)
        }
    }
}

@Test func midiSetupUsesOnlyTheSameOwnedChannelAndNeverSendsARelease() async throws {
    let router = ChannelRouter()
    let transport = MockKeyCmdTransport()
    let channel = MIDIKeyCommandsChannel(transport: transport)
    await router.register(channel)
    _ = await router.startAll()
    let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
    let owned = try #require(await router.learnChannel())
    #expect(owned === channel)
    let value: [UInt8] = [0xBF, 98, 127]
    try await owned.sendLearnValue(value, entry: entry, stillArmed: { true }) { await router.ownsLearnChannel(owned) }
    #expect(await transport.sentBytes == [value])
    #expect(await !owned.isReady(operation: entry.operation))
    await #expect(throws: CancellationError.self) {
        try await owned.sendLearnValue([0xBF, 98, 0], entry: entry, stillArmed: { true }) { true }
    }
    let other = try #require(MIDIKeyCommandBindingCatalog.checkEntries.first { $0 != entry })
    await #expect(throws: CancellationError.self) {
        try await owned.sendLearnValue([0xBF, other.cc, 127], entry: other, stillArmed: { true }) { true }
    }
    await router.register(MIDIKeyCommandsChannel(transport: MockKeyCmdTransport()))
    await #expect(throws: CancellationError.self) {
        try await owned.sendLearnValue(value, entry: entry, stillArmed: { true }) { await router.ownsLearnChannel(owned) }
    }
    #expect(await transport.sendAttempts == 1)
    await router.stopAll()
}

@Test func midiSetupUnavailablePortCannotLearn() async {
    let router = ChannelRouter()
    let transport = MockKeyCmdTransport()
    await transport.setReadiness(.init(available: false, detail: "unavailable"))
    await router.register(MIDIKeyCommandsChannel(transport: transport))
    _ = await router.startAll()
    let unavailable = await router.learnChannel()
    #expect(unavailable == nil)
    #expect(await transport.sendAttempts == 0)
    await router.stopAll()
}
