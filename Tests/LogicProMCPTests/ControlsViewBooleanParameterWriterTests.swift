@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite("ADR-011 / ADR-018 Controls-view Boolean parameters")
struct ControlsViewBooleanParameterWriterTests {
    @Test func rowStaticTextLabelBindsToItsSingleCheckbox() {
        let fixture = fixture(label: "Limiter On", controlRoles: [kAXCheckBoxRole as String])
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let resolved: Bool
        if case .found(.checkBox) = result {
            resolved = true
        } else {
            resolved = false
        }
        #expect(resolved)
    }

    @Test func fullWidthCheckboxSeparatorIsReadOnly() {
        for name in ["Limiter On", "Auto Release"] {
            let fixture = fixture(label: name + "：", controlRoles: [kAXCheckBoxRole as String])
            let read = ControlsViewBooleanParameterWriter.locate(
                label: name, in: fixture.window, forCompressorRead: true, runtime: fixture.runtime
            )
            guard case .found(.checkBox) = read else {
                Issue.record("The measured checkbox label did not resolve")
                continue
            }
            let write = ControlsViewBooleanParameterWriter.locate(
                label: name, in: fixture.window, runtime: fixture.runtime
            )
            guard case .refused = write else {
                Issue.record("Read-only evidence must not enable a write")
                continue
            }
        }
    }

    @Test func repeatedSeparatorCannotBindTheCatalogCheckbox() {
        for label in ["Limiter On::", "Limiter On : :", "Limiter On：:", "Limiter On:：", "Limiter On：："] {
            let fixture = fixture(label: label, controlRoles: [kAXCheckBoxRole as String])
            let result = ControlsViewBooleanParameterWriter.locate(
                label: "Limiter On", in: fixture.window, forCompressorRead: true, runtime: fixture.runtime
            )
            guard case .refused = result else {
                Issue.record("A repeated separator matched the catalog checkbox")
                continue
            }
        }
    }

    @Test(arguments: ["Limiter On::", "Limiter On:::", "Limiter On： : ："])
    func malformedCompetitorStillBlocksAnOtherwiseUniqueCheckbox(_ competing: String) {
        let fixture = fixture(label: "Limiter On:", controlRoles: [kAXCheckBoxRole as String])
        let builder = fixture.builder
        let table = builder.element(101)
        let row = builder.element(120)
        let cell = builder.element(121)
        let text = builder.element(122)
        let checkbox = builder.element(123)
        builder.setRole(row, kAXRowRole as String)
        builder.setRole(cell, kAXCellRole as String)
        builder.setRole(text, kAXStaticTextRole as String)
        builder.setRole(checkbox, kAXCheckBoxRole as String)
        builder.setAttribute(text, kAXValueAttribute as String, competing)
        builder.setChildren(cell, [text, checkbox])
        builder.setChildren(row, [cell])
        let rows = [builder.element(102), row]
        builder.setChildren(table, rows)
        builder.setAttribute(table, kAXRowsAttribute as String, rows)
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On", in: fixture.window, runtime: fixture.runtime
        )
        guard case .refused(.rowLabelAmbiguous) = result else {
            Issue.record("A competing malformed row must keep the target ambiguous")
            return
        }
    }

    @Test func replacedLabelCannotAuthorizeTheReplacementCheckbox() {
        let f = fixture(label: "Limiter On:", controlRoles: [kAXCheckBoxRole as String])
        let builder = f.builder
        let replacement = builder.element(106)
        builder.setRole(replacement, kAXStaticTextRole as String)
        builder.setAttribute(replacement, kAXValueAttribute as String, "Auto Release:")
        let runtime = builder.makeAXRuntime(attributeValueResultHandler: { element, attribute in
            if CFEqual(element, builder.element(105)), attribute == (kAXValueAttribute as String) {
                builder.setChildren(builder.element(103), [builder.element(106), builder.element(110)])
            }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On", in: f.window, runtime: runtime
        )
        guard case .refused(.rowStructureInvalid) = result else {
            Issue.record("A detached label must not bind the replacement row's checkbox")
            return
        }
    }

    @Test func aSecondTrailingColonDoesNotMatchTheRequestedLabel() {
        let f = fixture(label: "Limiter On::", controlRoles: [kAXCheckBoxRole as String])
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On", in: f.window, runtime: f.runtime
        )
        guard case .refused(.rowLabelAmbiguous) = result else {
            Issue.record("A malformed competitor must not authorize a control")
            return
        }
    }

    @Test(arguments: ["Gain:", "Gain："])
    func sectionMustMatchAfterReadingRawLabels(_ observed: String) {
        let f = fixture(label: observed, controlRoles: [kAXSliderRole as String])
        let builder = f.builder
        let table = builder.element(101)
        let heading = builder.element(120)
        let cell = builder.element(121)
        let text = builder.element(122)
        builder.setRole(heading, kAXRowRole as String)
        builder.setRole(cell, kAXCellRole as String)
        builder.setRole(text, kAXStaticTextRole as String)
        builder.setAttribute(text, kAXValueAttribute as String, "Side Chain Filter:")
        builder.setChildren(cell, [text])
        builder.setChildren(heading, [cell])
        let rows = [heading, builder.element(102)]
        builder.setChildren(table, rows)
        builder.setAttribute(table, kAXRowsAttribute as String, rows)
        let result = ControlsViewBooleanParameterWriter.rowControls(
            label: "Gain", section: "Side Chain Filter", in: f.window, forCompressorRead: true, runtime: f.runtime
        )
        guard case .success(let controls) = result else {
            Issue.record("Expected the labelled section to resolve")
            return
        }
        #expect(controls.count == 1)
        if observed == "Gain：" {
            let unscoped = ControlsViewBooleanParameterWriter.rowControls(
                label: "Gain", in: f.window, runtime: f.runtime
            )
            if case .success = unscoped { Issue.record("Unscoped row must stay unavailable") }
        }
        let wrong = ControlsViewBooleanParameterWriter.rowControls(
            label: "Gain", section: "Other", in: f.window, forCompressorRead: true, runtime: f.runtime
        )
        guard case .failure(.rowLabelNotFound) = wrong else {
            Issue.record("Another section cannot authorize Gain")
            return
        }
    }

    @Test func rowWithTwoCandidateControlsRefusesWithoutTraversalOrder() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String, kAXSliderRole as String]
        )
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refused: Bool
        if case .refused(.controlAmbiguous) = result {
            refused = true
        } else {
            refused = false
        }
        #expect(refused)
    }

    @Test func rowWithoutAXStaticTextLabelRefuses() {
        let fixture = fixture(label: nil, controlRoles: [kAXCheckBoxRole as String])
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refused: Bool
        if case .refused(.rowLabelMissing) = result {
            refused = true
        } else {
            refused = false
        }
        #expect(refused)
    }

    @Test func rowWithTwoCellsRefusesRatherThanBindingTheRow() {
        let fixture = fixture(label: "Limiter On", controlRoles: [kAXCheckBoxRole as String])
        let labelCell = fixture.builder.element(103)
        let controlCell = fixture.builder.element(104)
        let label = fixture.builder.element(105)
        let checkbox = fixture.builder.element(110)
        fixture.builder.setRole(controlCell, kAXCellRole as String)
        fixture.builder.setChildren(labelCell, [label])
        fixture.builder.setChildren(controlCell, [checkbox])
        fixture.builder.setChildren(fixture.builder.element(102), [labelCell, controlCell])

        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refused: Bool
        if case .refused(.rowStructureInvalid) = result {
            refused = true
        } else {
            refused = false
        }
        #expect(refused)
    }

    @Test func rowWithTwoNonemptyStaticTextLabelsRefuses() {
        let fixture = fixture(label: "Limiter On", controlRoles: [kAXCheckBoxRole as String])
        let secondLabel = fixture.builder.element(106)
        let cell = fixture.builder.element(103)
        fixture.builder.setRole(secondLabel, kAXStaticTextRole as String)
        fixture.builder.setAttribute(secondLabel, kAXValueAttribute as String, "Auto Release")
        fixture.builder.setChildren(cell, [fixture.builder.element(105), secondLabel, fixture.builder.element(110)])

        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refused: Bool
        if case .refused(.rowLabelAmbiguous) = result {
            refused = true
        } else {
            refused = false
        }
        #expect(refused)
    }

    @Test func AXRowsUnsupportedFallsBackToAXChildrenForTheLabelledRow() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String],
            axRowsReadStatus: AXError.attributeUnsupported.rawValue
        )
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )
        let found: Bool
        if case .found(.checkBox) = result {
            found = true
        } else {
            found = false
        }
        #expect(found)
    }

    @Test func AXRowsNoValueFallsBackToAXChildrenForTheLabelledRow() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String],
            axRowsReadStatus: AXError.noValue.rawValue
        )
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )
        let found: Bool
        if case .found(.checkBox) = result {
            found = true
        } else {
            found = false
        }
        #expect(found)
    }

    @Test func AXRowsReadFailureOtherThanAbsenceRefusesInsteadOfUsingChildren() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String],
            axRowsReadStatus: AXError.cannotComplete.rawValue
        )
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refused: Bool
        if case .refused(.accessibilityReadFailed) = result {
            refused = true
        } else {
            refused = false
        }
        #expect(refused)
    }

    @Test func malformedAXRowsPayloadRefusesInsteadOfClaimingTheTableHasNoRows() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String],
            axRowsMalformed: true
        )
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refusedForMalformedRows: Bool
        if case .refused(.accessibilityReadMalformed) = result {
            refusedForMalformedRows = true
        } else {
            refusedForMalformedRows = false
        }
        #expect(refusedForMalformedRows)
    }

    @Test func secondControlWhoseRoleReadFailsRefusesTheWholeBinding() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String, kAXButtonRole as String],
            roleReadFailureElementIDs: [111]
        )
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refusedForUnreadableCandidate: Bool
        if case .refused(.accessibilityReadFailed) = result {
            refusedForUnreadableCandidate = true
        } else {
            refusedForUnreadableCandidate = false
        }
        #expect(refusedForUnreadableCandidate)
    }

    @Test func unreadableRoleWhileFilteringFallbackRowsRefusesTheWholeBinding() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String],
            axRowsReadStatus: AXError.attributeUnsupported.rawValue,
            roleReadFailureElementIDs: [112]
        )
        let table = fixture.builder.element(101)
        let unreadableNonRow = fixture.builder.element(112)
        fixture.builder.setChildren(table, [fixture.builder.element(102), unreadableNonRow])

        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refusedForUnreadableFallbackRow: Bool
        if case .refused(.accessibilityReadFailed) = result {
            refusedForUnreadableFallbackRow = true
        } else {
            refusedForUnreadableFallbackRow = false
        }
        #expect(refusedForUnreadableFallbackRow)
    }

    @Test func unreadableRoleWhileFilteringCellsRefusesTheWholeBinding() {
        let fixture = fixture(
            label: "Limiter On",
            controlRoles: [kAXCheckBoxRole as String],
            roleReadFailureElementIDs: [113]
        )
        let row = fixture.builder.element(102)
        let unreadableNonCell = fixture.builder.element(113)
        fixture.builder.setChildren(row, [fixture.builder.element(103), unreadableNonCell])

        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Limiter On",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refusedForUnreadableCell: Bool
        if case .refused(.accessibilityReadFailed) = result {
            refusedForUnreadableCell = true
        } else {
            refusedForUnreadableCell = false
        }
        #expect(refusedForUnreadableCell)
    }

    @Test func unchangedReadbackRefusesWithoutAnUnneededCompensatingPress() {
        let builder = FakeAXRuntimeBuilder()
        let checkbox = builder.element(10)
        builder.setRole(checkbox, kAXCheckBoxRole as String)
        builder.setAttribute(checkbox, kAXValueAttribute as String, false)
        let runtime = builder.makeAXRuntime(appElement: builder.element(1))

        let result = ControlsViewBooleanParameterWriter.pressAndVerify(
            checkbox,
            requested: true,
            runtime: runtime
        )

        let refused = !result.verified
        let restoreAttempted = result.restoreAttempted
        let actionCount = builder.actionCalls.filter {
            $0.elementID == builder.elementID(checkbox)
                && $0.action == (kAXPressAction as String)
        }.count
        let attemptedOnlyTheInitialPress = actionCount == 1
        #expect(refused)
        #expect(!restoreAttempted)
        #expect(attemptedOnlyTheInitialPress)
    }

    @Test func statusZeroPressWithUnchangedReadbackNeverReportsSuccess() {
        final class PressCount: @unchecked Sendable { var value = 0 }
        let count = PressCount()
        let builder = FakeAXRuntimeBuilder()
        let checkbox = builder.element(20)
        builder.setRole(checkbox, kAXCheckBoxRole as String)
        builder.setAttribute(checkbox, kAXValueAttribute as String, false)
        let runtime = builder.makeAXRuntime(
            appElement: builder.element(2),
            setAttributeHandler: nil,
            performActionHandler: { element, action in
                guard element == checkbox, action == (kAXPressAction as String) else { return false }
                count.value += 1
                // Models AX status 0: it is accepted, but AXValue never moves.
                return true
            }
        )

        let result = ControlsViewBooleanParameterWriter.pressAndVerify(
            checkbox,
            requested: true,
            runtime: runtime
        )

        let refused = !result.verified
        let noCompensatingPress = count.value == 1
        #expect(refused)
        #expect(noCompensatingPress)
    }

    @Test func unreadableCheckboxValueRefusesBeforeAnyPress() {
        let builder = FakeAXRuntimeBuilder()
        let checkbox = builder.element(21)
        builder.setRole(checkbox, kAXCheckBoxRole as String)
        builder.setAttribute(checkbox, kAXValueAttribute as String, false)
        let runtime = builder.makeAXRuntime(
            appElement: builder.element(2),
            attributeValueHandler: { element, attribute in
                if CFEqual(element, checkbox), attribute == (kAXValueAttribute as String) {
                    return .some(nil)
                }
                return nil
            },
            setAttributeHandler: nil,
            performActionHandler: nil
        )

        let result = ControlsViewBooleanParameterWriter.pressAndVerify(
            checkbox,
            requested: true,
            runtime: runtime
        )

        let valueReadRefusedTheWrite = !result.verified && !result.pressAttempted
        let noCheckboxActionWasSent = builder.actionCalls.isEmpty
        #expect(valueReadRefusedTheWrite)
        #expect(noCheckboxActionWasSent)
    }

    @Test func invalidCheckboxValueRefusesWithoutAReread() {
        final class ReadCount: @unchecked Sendable { var value = 0 }
        let reads = ReadCount()
        let invalidElement = AXHelpers.AXStatusError(raw: AXError.invalidUIElement.rawValue)
        let builder = FakeAXRuntimeBuilder()
        let checkbox = builder.element(22)
        builder.setRole(checkbox, kAXCheckBoxRole as String)
        builder.setAttribute(checkbox, kAXValueAttribute as String, false)
        let runtime = builder.makeAXRuntime(
            appElement: builder.element(2),
            attributeValueResultHandler: { element, attribute in
                guard CFEqual(element, checkbox), attribute == (kAXValueAttribute as String) else {
                    return nil
                }
                reads.value += 1
                return .failure(invalidElement)
            },
            setAttributeHandler: nil,
            performActionHandler: nil
        )

        let result = ControlsViewBooleanParameterWriter.pressAndVerify(
            checkbox,
            requested: true,
            runtime: runtime
        )

        let refusedBeforeWriting = !result.verified && !result.pressAttempted
        let valueWasReadOnce = reads.value == 1
        let namesInvalidElementStatus: Bool
        if let refusal = result.refusal {
            namesInvalidElementStatus = refusal.contains("-25202")
        } else {
            namesInvalidElementStatus = false
        }
        // Mutation: route checkbox AXValue through the structural re-read loop.
        #expect(refusedBeforeWriting)
        #expect(valueWasReadOnce)
        #expect(namesInvalidElementStatus)
    }

    @Test func controlsViewSliderIsRefusedWithTheMeasuredNonactuationReason() {
        let fixture = fixture(label: "Gain", controlRoles: [kAXSliderRole as String])
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Gain",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refused: Bool
        if case .found(let control) = result,
           control.failure == .sliderNotActuable {
            refused = true
        } else {
            refused = false
        }
        #expect(refused)
    }

    @Test func controlsViewPopupIsRefusedAsUnnameableWithoutAMenuAction() {
        let fixture = fixture(label: "Circuit Type", controlRoles: [kAXPopUpButtonRole as String])
        let result = ControlsViewBooleanParameterWriter.locate(
            label: "Circuit Type",
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refused: Bool
        if case .found(let control) = result,
           control.failure == .popupNotAddressableByName {
            refused = true
        } else {
            refused = false
        }
        let tookNoAction = fixture.builder.actionCalls.isEmpty
        #expect(refused)
        #expect(tookNoAction)
    }

    @Test func describedSlidersConfirmNativeEditorDespiteContradictoryTitle() {
        let fixture = viewFixture(entry: .editor, title: "컨트롤", behavior: .switchesStructure)

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let confirmed: Bool
        if case .ready = result {
            confirmed = true
        } else {
            confirmed = false
        }
        let titleWasNotNeeded = fixture.builder.actionCalls.isEmpty
        #expect(confirmed)
        #expect(titleWasNotNeeded)
    }

    @Test(arguments: [0, 8])
    func describedEditorSliderWinsOverTheStrongestLabelControlTableShape(_ depth: Int) {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(29_910)
        let switcher = builder.element(29_911)
        let slider = builder.element(29_912)
        let browserTable = builder.element(29_913)
        let browserRow = builder.element(29_914)
        let browserCell = builder.element(29_915)
        let browserTitle = builder.element(29_916)
        let browserCheckbox = builder.element(29_917)
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(switcher, kAXMenuButtonRole as String)
        builder.setAttribute(switcher, kAXDescriptionAttribute as String, "보기")
        builder.setRole(slider, kAXSliderRole as String)
        builder.setAttribute(slider, kAXDescriptionAttribute as String, "Threshold")
        builder.setRole(browserTable, kAXTableRole as String)
        builder.setRole(browserRow, kAXRowRole as String)
        builder.setRole(browserCell, kAXCellRole as String)
        builder.setRole(browserTitle, kAXStaticTextRole as String)
        builder.setAttribute(browserTitle, kAXValueAttribute as String, "Limiter On")
        builder.setRole(browserCheckbox, kAXCheckBoxRole as String)
        builder.setAttribute(browserCheckbox, kAXValueAttribute as String, false)
        builder.setChildren(browserCell, [browserTitle, browserCheckbox])
        builder.setChildren(browserRow, [browserCell])
        builder.setChildren(browserTable, [browserRow])
        builder.setAttribute(browserTable, kAXRowsAttribute as String, [browserRow])
        // Keep the competing Controls table visible to a shallow traversal.
        // Only the buried slider can prove the entry view is Editor.
        var children = [slider]
        for level in 0..<depth {
            let group = builder.element(29_920 + level)
            builder.setRole(group, kAXGroupRole as String)
            builder.setChildren(group, children)
            children = [group]
        }
        builder.setChildren(window, [switcher, browserTable] + children)

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: window,
            runtime: builder.makeAXRuntime(appElement: builder.element(29_900))
        )
        let confirmedEditor: Bool
        if case .ready = result {
            confirmedEditor = true
        } else {
            confirmedEditor = false
        }
        #expect(confirmedEditor)
        #expect(builder.actionCalls.isEmpty)
    }

    @Test func failedSwitcherCensusRefusesBeforeItCanChooseASwitcherToPress() {
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            readFailure: .switcherCensus
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refusedForCensusRead: Bool
        if case let .refused(.viewEvidenceReadFailed(.switcherCensus(observed)), restoration: nil) = result {
            refusedForCensusRead = observed == readFailure
        } else {
            refusedForCensusRead = false
        }
        #expect(refusedForCensusRead)
    }

    @Test func failedSwitcherDescriptionRefusesBeforeItCanChooseASwitcherToPress() {
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            readFailure: .switcherDescription
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refusedForDescriptionRead: Bool
        if case let .refused(.viewEvidenceReadFailed(.switcherDescription(observed)), restoration: nil) = result {
            refusedForDescriptionRead = observed == readFailure
        } else {
            refusedForDescriptionRead = false
        }
        #expect(refusedForDescriptionRead)
    }

    @Test func describedSwitcherCannotExcludeAnUnreadableCompetitor() {
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            additionalSwitcherDescriptionFailure: true,
            viewSettleDelay: 0
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )

        guard case .refused(.viewEvidenceReadFailed(.switcherDescription), restoration: nil) = result else {
            Issue.record("An unreadable menu button could be a second view switcher")
            return
        }
        #expect(fixture.switcherActions.value.isEmpty)
    }

    @Test func failedSliderCensusRefusesRatherThanTreatingNoTableAsEditorEvidence() {
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            readFailure: .sliderCensus
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refusedForTheMeasuredReadFailure: Bool
        if case let .refused(.viewEvidenceReadFailed(.sliderCensus(observed)), restoration: nil) = result {
            refusedForTheMeasuredReadFailure = observed == readFailure
        } else {
            refusedForTheMeasuredReadFailure = false
        }
        #expect(refusedForTheMeasuredReadFailure)
    }

    @Test func invalidSliderCensusIsRereadAndTheControlsCheckboxWriteProceeds() {
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            menuRevealAfterPolls: 0,
            readFailure: .sliderCensusInvalidOnce,
            viewSettleDelay: 0
        )

        let prepared = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            windowRefresher: fixture.windowRefresher,
            runtime: fixture.runtime
        )
        let writeProceeded: Bool
        if case let .ready(session) = prepared,
           case let .found(.checkBox(checkbox)) = ControlsViewBooleanParameterWriter.locate(
               label: "Limiter On",
               in: fixture.window,
               runtime: fixture.runtime
           ) {
            let toggle = ControlsViewBooleanParameterWriter.pressAndVerify(
                checkbox,
                requested: true,
                runtime: fixture.runtime
            )
            _ = session.restore()
            writeProceeded = toggle.verified
        } else {
            writeProceeded = false
        }
        let selectedControls = fixture.controlsSelections.value == 1
        // Mutation: return the first -25202 instead of re-resolving and rereading.
        #expect(writeProceeded)
        #expect(selectedControls)
    }

    @Test func invalidSliderCensusThatPersistsRefusesWithItsPhaseAndAttemptCount() {
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            readFailure: .sliderCensusInvalidAlways
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            windowRefresher: fixture.windowRefresher,
            runtime: fixture.runtime
        )
        let reportsRetriedEvidenceFailure: Bool
        if case let .refused(failure, restoration: nil) = result {
            let diagnostics = failure.responseDiagnostics
            let phase = diagnostics["plugin_view_switch_phase"] as? String
            let attempts = diagnostics["plugin_view_evidence_read_attempts"] as? Int
            reportsRetriedEvidenceFailure = phase == "view_evidence_read_failed"
                && attempts == 3
                && failure.observation.contains("after 3 attempts")
        } else {
            reportsRetriedEvidenceFailure = false
        }
        // Mutation: raise the retry bound above two extra re-reads, or return
        // the first invalid-element census directly.
        #expect(reportsRetriedEvidenceFailure)
    }

    @Test func completeNoTableConfirmsEditorDespiteUnavailableSliderDescriptions() {
        let fixture = viewFixture(entry: .editor, title: "50%", behavior: .switchesStructure,
                                  readFailure: .sliderDescription)
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls, in: fixture.window, headerBoundUndescribedView: { _ in true }, runtime: fixture.runtime)
        let session: ControlsViewBooleanParameterWriter.ViewSession?
        if case let .ready(observed) = result { session = observed } else { session = nil }
        #expect(session != nil)
        guard let session else { return }
        #expect(fixture.controlsSelections.value == 1)
        let restored = session.restore()
        #expect(restored.confirmed)
        #expect(fixture.editorSelections.value == 1)
    }

    @Test(arguments: [0, 1])
    func noTableCannotReplaceEndedHeaderBindingWhenDescriptionsFail(_ successfulWitnessReads: Int) {
        let fixture = viewFixture(entry: .editor, title: "50%", behavior: .switchesStructure,
                                  readFailure: .sliderDescription)
        var reads = 0
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls, in: fixture.window, headerBoundUndescribedView: { _ in
                reads += 1
                return reads <= successfulWitnessReads
            }, runtime: fixture.runtime)
        let refused: Bool
        if case .refused(.viewEvidenceReadFailed(.sliderDescription), restoration: nil) = result {
            refused = true
        } else { refused = false }
        #expect(refused)
        #expect(fixture.builder.actionCalls.isEmpty)
    }

    @Test(arguments: ["컨트롤", "편집기", "50%", "unknown"])
    func boundReadStillRequiresAnAgreeingControlsSwitcherWhenDescriptionsFail(_ title: String) {
        let fixture = viewFixture(entry: .controls, title: title, behavior: .switchesStructure,
                                  additionalSliderDescriptionFailure: true)
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls, in: fixture.window, headerBoundUndescribedView: { _ in true }, runtime: fixture.runtime)
        let ready: Bool
        if case .ready = result { ready = true } else { ready = false }
        if title == "컨트롤" { #expect(ready) } else { #expect(!ready) }
        #expect(fixture.builder.actionCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func boundViewStructuralTransitionIsUnconfirmedUntilStable(_ afterSelection: Bool) {
        let fixture = viewFixture(entry: .editor, title: "50%", behavior: .neverChanges,
            menuRevealAfterPolls: 0, readFailure: .sliderDescription,
            additionalSliderDescriptionFailure: true, viewSettleDelay: 0)
        var transitioned = false
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls, in: fixture.window, confirmationTimeout: 0.25,
            headerBoundUndescribedView: { view in
                if view == .editor, !transitioned,
                   !afterSelection || fixture.controlsSelections.value == 1 {
                    fixture.builder.setChildren(fixture.window,
                        [fixture.originalSwitcher, fixture.builder.element(916), fixture.controlsTable])
                    fixture.builder.setAttribute(fixture.originalSwitcher, kAXTitleAttribute as String, "컨트롤")
                    transitioned = true
                }
                return true
            }, runtime: fixture.runtime)
        #expect(transitioned)
        if afterSelection {
            let ready: Bool
            if case .ready = result { ready = true } else { ready = false }
            #expect(ready)
            #expect(fixture.controlsSelections.value == 1)
        } else {
            let refused: Bool
            if case .refused = result { refused = true } else { refused = false }
            #expect(refused)
            #expect(fixture.builder.actionCalls.isEmpty)
        }
    }

    @Test func boundReadDoesNotOverrideAnUnreadableViewSwitcher() {
        let fixture = viewFixture(entry: .controls, title: "컨트롤", behavior: .switchesStructure,
                                  allDescriptionReadsFail: true)
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls, in: fixture.window, headerBoundUndescribedView: { _ in true }, runtime: fixture.runtime)
        let refused: Bool
        if case .refused = result { refused = true } else { refused = false }
        #expect(refused)
        #expect(fixture.builder.actionCalls.isEmpty)
    }

    @Test func failedSliderDescriptionRefusesRatherThanConfirmingAnUnrelatedTableAsControls() {
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            readFailure: .sliderDescription,
            includeControlsTableBesideEditor: true
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refusedForTheSliderDescription: Bool
        if case let .refused(.viewEvidenceReadFailed(.sliderDescription(observed)), restoration: nil) = result {
            refusedForTheSliderDescription = observed == readFailure
        } else {
            refusedForTheSliderDescription = false
        }
        let tableDidNotAuthorizeAViewChoice = fixture.builder.actionCalls.isEmpty
        #expect(refusedForTheSliderDescription)
        #expect(tableDidNotAuthorizeAViewChoice)
    }

    @Test func allDescriptionFailuresRefuseControlsClassificationWhenNoDescribedSliderWasObserved() {
        let fixture = viewFixture(
            entry: .controls,
            title: "컨트롤",
            behavior: .switchesStructure,
            allDescriptionReadsFail: true
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refusedForDescriptionRead: Bool
        if case .refused(.viewEvidenceReadFailed(.sliderDescription), restoration: nil) = result {
            refusedForDescriptionRead = true
        } else {
            refusedForDescriptionRead = false
        }
        let tableDidNotConfirmTheView = fixture.builder.actionCalls.isEmpty
        #expect(refusedForDescriptionRead)
        #expect(tableDidNotConfirmTheView)
    }

    @Test func allDescriptionFailuresRefuseEditorClassificationWhenNoDescriptionWasReadable() {
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            allDescriptionReadsFail: true
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refusedForDescriptionRead: Bool
        if case .refused(.viewEvidenceReadFailed(.sliderDescription), restoration: nil) = result {
            refusedForDescriptionRead = true
        } else {
            refusedForDescriptionRead = false
        }
        let missingTableDidNotConfirmTheView = fixture.builder.actionCalls.isEmpty
        #expect(refusedForDescriptionRead)
        #expect(missingTableDidNotConfirmTheView)
    }

    @Test func describedSliderConfirmsEditorAfterAnotherDescriptionReadFails() {
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            includeControlsTableBesideEditor: true,
            additionalSliderDescriptionFailure: true
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let editorWasConfirmed: Bool
        if case .ready = result {
            editorWasConfirmed = true
        } else {
            editorWasConfirmed = false
        }
        let describedSliderConfirmedTheAlreadySelectedView = fixture.builder.actionCalls.isEmpty
        #expect(editorWasConfirmed)
        #expect(describedSliderConfirmedTheAlreadySelectedView)
    }

    @Test func failedViewMenuItemCensusRefusesInsteadOfReportingMissingItem() {
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            readFailure: .menuItemCensus
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let refusedForMenuItemCensusRead: Bool
        if case let .refused(.viewEvidenceReadFailed(.menuItemCensus(observed)), restoration: nil) = result {
            refusedForMenuItemCensusRead = observed == readFailure
        } else {
            refusedForMenuItemCensusRead = false
        }
        #expect(refusedForMenuItemCensusRead)
    }

    @Test func failedControlsTableCensusLeavesTheEntryViewUnconfirmed() {
        let fixture = viewFixture(
            entry: .controls,
            title: "컨트롤",
            behavior: .switchesStructure,
            readFailure: .tableCensus
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let entryViewWasUnconfirmed: Bool
        if case .refused(.entryViewNotConfirmed, restoration: nil) = result {
            entryViewWasUnconfirmed = true
        } else {
            entryViewWasUnconfirmed = false
        }
        #expect(entryViewWasUnconfirmed)
    }

    @Test(arguments: [false, true])
    func failedControlsRowReadLeavesTheTableUnconfirmed(_ fail: Bool) {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(29_930)
        let switcher = builder.element(29_931)
        let table = builder.element(29_932)
        let unreadableRow = builder.element(29_933)
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(switcher, kAXMenuButtonRole as String)
        builder.setAttribute(switcher, kAXDescriptionAttribute as String, "보기")
        builder.setRole(table, kAXTableRole as String)
        let cell = builder.element(29_934), label = builder.element(29_935), checkbox = builder.element(29_936)
        builder.setRole(unreadableRow, kAXRowRole as String)
        builder.setRole(cell, kAXCellRole as String)
        builder.setRole(label, kAXStaticTextRole as String)
        builder.setAttribute(label, kAXValueAttribute as String, "Limiter On")
        builder.setRole(checkbox, kAXCheckBoxRole as String)
        builder.setAttribute(checkbox, kAXValueAttribute as String, false)
        builder.setChildren(cell, [label, checkbox])
        builder.setChildren(unreadableRow, [cell])
        builder.setChildren(table, [unreadableRow])
        let enumeratingRows = MutableBox(false), roleReads = MutableBox(0)
        builder.setAttribute(table, kAXRowsAttribute as String, [unreadableRow])
        builder.setChildren(window, [switcher, table])
        let runtime = builder.makeAXRuntime(
            appElement: builder.element(29_900),
            attributeValueResultHandler: { element, attribute in
                if CFEqual(element, table), attribute == kAXRowsAttribute as String { enumeratingRows.value = true }
                if enumeratingRows.value, CFEqual(element, unreadableRow), attribute == kAXRoleAttribute as String {
                    roleReads.value += 1
                    if fail { return .failure(readFailure) }
                }
                return nil
            },
            setAttributeHandler: nil,
            performActionHandler: nil
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: window,
            runtime: runtime
        )
        #expect(roleReads.value > 0)
        switch result {
        case .ready: #expect(!fail)
        case .refused(.entryViewNotConfirmed, restoration: nil): #expect(fail)
        default: Issue.record("Unexpected view classification")
        }
    }

    @Test func tableWhoseRowsCarryNoLabelControlPairDoesNotConfirmControls() {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(29_920)
        let switcher = builder.element(29_921)
        let table = builder.element(29_922)
        let row = builder.element(29_923)
        let cell = builder.element(29_924)
        let heading = builder.element(29_925)
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(switcher, kAXMenuButtonRole as String)
        builder.setAttribute(switcher, kAXDescriptionAttribute as String, "보기")
        builder.setRole(table, kAXTableRole as String)
        builder.setRole(row, kAXRowRole as String)
        builder.setRole(cell, kAXCellRole as String)
        builder.setRole(heading, kAXStaticTextRole as String)
        builder.setAttribute(heading, kAXValueAttribute as String, "Dynamics")
        builder.setChildren(cell, [heading])
        builder.setChildren(row, [cell])
        builder.setChildren(table, [row])
        builder.setAttribute(table, kAXRowsAttribute as String, [row])
        builder.setChildren(window, [switcher, table])

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: window,
            runtime: builder.makeAXRuntime(appElement: builder.element(29_900))
        )
        let refusedBecauseTheTableCannotProveControls: Bool
        if case .refused(.entryViewNotConfirmed, restoration: nil) = result {
            refusedBecauseTheTableCannotProveControls = true
        } else {
            refusedBecauseTheTableCannotProveControls = false
        }
        #expect(refusedBecauseTheTableCannotProveControls)
    }

    @Test func controlsTableWithHeadingRowsAndParameterPairConfirmsControls() {
        let fixture = viewFixture(entry: .controls, title: "편집기", behavior: .switchesStructure)

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let confirmed: Bool
        if case .ready = result {
            confirmed = true
        } else {
            confirmed = false
        }
        let titleWasNotNeeded = fixture.builder.actionCalls.isEmpty
        #expect(confirmed)
        #expect(titleWasNotNeeded)
    }

    @Test func viewFixtureRequiresAXPressToRevealAndAXPickToSelect() {
        let fixture = viewFixture(entry: .editor, title: "편집기", behavior: .switchesStructure)
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let confirmed: Bool
        if case .ready = result {
            confirmed = true
        } else {
            confirmed = false
        }
        let revealedWithPress = fixture.switcherActions.value == [kAXPressAction as String]
        let selectedWithPick = fixture.menuItemActions.value == [kAXPickAction as String]
        let menuWasPolledUntilVisible = fixture.menuCensusPolls.value > 1
        #expect(confirmed)
        #expect(revealedWithPress)
        #expect(selectedWithPick)
        #expect(menuWasPolledUntilVisible)
    }

    @Test func disabledViewMenuItemIsNeverPicked() {
        let fixture = viewFixture(entry: .editor, title: "편집기", behavior: .switchesStructure)
        fixture.builder.setAttribute(fixture.builder.element(904), kAXEnabledAttribute as String, false)

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refusedForDisabledItem: Bool
        if case .refused(.viewMenuItemDisabled(.controls), restoration: nil) = result {
            refusedForDisabledItem = true
        } else {
            refusedForDisabledItem = false
        }
        let noMenuItemAction = fixture.menuItemActions.value.isEmpty
        #expect(refusedForDisabledItem)
        #expect(noMenuItemAction)
    }

    @Test func unreadableViewMenuItemEnabledStateIsNeverPicked() {
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let fixture = viewFixture(
            entry: .editor,
            title: "편집기",
            behavior: .switchesStructure,
            menuItemEnabledReadFails: true
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refusedForEnabledRead: Bool
        if case let .refused(.viewEvidenceReadFailed(.menuItemEnabled(observed)), restoration: nil) = result {
            refusedForEnabledRead = observed == readFailure
        } else {
            refusedForEnabledRead = false
        }
        let noMenuItemAction = fixture.menuItemActions.value.isEmpty
        #expect(refusedForEnabledRead)
        #expect(noMenuItemAction)
    }

    @Test func switchThatNeverChangesStructureRefusesWithinDeadlineAndLeavesEntryView() {
        let fixture = viewFixture(
            entry: .controls,
            title: "[100%]",
            behavior: .neverChanges,
            menuRevealAfterPolls: 3
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            confirmationTimeout: 0.025,
            runtime: fixture.runtime
        )

        let refused: Bool
        if case .refused(.viewStructureDidNotConfirm(.editor, _), restoration: _) = result {
            refused = true
        } else {
            refused = false
        }
        // Both waits have to use the 25 ms `confirmationTimeout` passed in
        // above rather than the 3 s default. A structural census is what
        // `waitForView` repeats while it waits, so dropping the argument
        // multiplies this count: measured 2026-09-07, 13 censuses with the
        // argument and 119 without it. A loaded runner only makes the wait
        // loop turn *fewer* times, so scheduling cannot cross this ceiling —
        // unlike the wall clock it replaces, which failed three times on CI
        // for branches containing no Swift at all (#804).
        // `menuRevealAfterPolls: 3` keeps a nonzero fixture reveal on both the
        // attempted switch and the restoration, so this stays a
        // bounded-deadline test rather than an instant fixture.
        let boundedBySuppliedTimeout = fixture.windowStructureCensuses.value <= 20
        let attemptedEditorSelection = fixture.editorSelections.value == 1
        let entryStructureRemainedControls = controlsStructureIsPresent(fixture)
        #expect(refused)
        #expect(boundedBySuppliedTimeout)
        #expect(attemptedEditorSelection)
        #expect(entryStructureRemainedControls)
    }

    /// The control for the ceiling above, and the reason it discriminates.
    ///
    /// A ceiling nobody can cross is not a ceiling. This is the same fixture and
    /// the same refusal with the `confirmationTimeout` argument left off, so the
    /// writer's own 3 s `viewConfirmationTimeout` governs, and the census count
    /// has to land in a different order of magnitude — measured 2026-09-07 at
    /// 119 against 13. The bound here is a FLOOR because load takes the count
    /// down and never up: a machine slow enough to turn this loop fewer than 40
    /// times has failed for a reason worth seeing.
    ///
    /// It costs the ~3 s it is bounding. That is the price of the two
    /// assertions meaning anything together, and it buys back the mutation run
    /// that would otherwise have to be done by hand to read this number again.
    @Test func viewSwitchWithNoSuppliedTimeoutWaitsOnTheWritersOwnThreeSecondDefault() {
        let fixture = viewFixture(
            entry: .controls,
            title: "[100%]",
            behavior: .neverChanges,
            menuRevealAfterPolls: 3
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let refused: Bool
        if case .refused(.viewStructureDidNotConfirm(.editor, _), restoration: _) = result {
            refused = true
        } else {
            refused = false
        }
        let waitedOnTheDefault = fixture.windowStructureCensuses.value >= 40
        #expect(refused)
        #expect(waitedOnTheDefault)
    }

    @Test func menuThatNeverAppearsRefusesWithTheAppearanceDeadline() {
        let fixture = viewFixture(
            entry: .editor,
            title: "[100%]",
            behavior: .switchesStructure,
            menuRevealAfterPolls: nil
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            menuAppearanceTimeout: 0.025,
            runtime: fixture.runtime
        )

        let refusedForAppearanceDeadline: Bool
        if case .refused(.viewMenuDidNotAppearBeforeDeadline, restoration: _) = result {
            refusedForAppearanceDeadline = true
        } else {
            refusedForAppearanceDeadline = false
        }
        #expect(refusedForAppearanceDeadline)
    }

    @Test func unreadableMenuRefusesWithTheReadFailureRatherThanTheDeadline() {
        let readFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let fixture = viewFixture(
            entry: .editor,
            title: "[100%]",
            behavior: .switchesStructure,
            menuReadFailure: readFailure
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls,
            in: fixture.window,
            menuAppearanceTimeout: 0.025,
            runtime: fixture.runtime
        )

        let refusedForTheObservedReadFailure: Bool
        if case let .refused(.viewMenuReadFailed(observed), restoration: _) = result {
            refusedForTheObservedReadFailure = observed == readFailure
        } else {
            refusedForTheObservedReadFailure = false
        }
        #expect(refusedForTheObservedReadFailure)
    }

    @Test func slowerThanConfirmationDeadlineRefusesAndRestoresTheEntryView() {
        let fixture = viewFixture(
            entry: .controls,
            title: "[100%]",
            behavior: .switchesStructure,
            // Intentionally shorter than the measured 527–785 ms structural
            // settle: this test isolates its timeout from menu appearance.
            menuRevealAfterPolls: 0,
            viewSettleDelay: 0.15
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            menuAppearanceTimeout: 0.025,
            confirmationTimeout: 0.025,
            runtime: fixture.runtime
        )

        let refusedForSettleDeadline: Bool
        if case .refused(.viewStructureDidNotConfirm(.editor, _), restoration: _) = result {
            refusedForSettleDeadline = true
        } else {
            refusedForSettleDeadline = false
        }
        Thread.sleep(forTimeInterval: 0.175)
        let entryStructureWasRestored = controlsStructureIsPresent(fixture)
        let restorationWasExplicitlySelected = fixture.controlsSelections.value == 1
        #expect(refusedForSettleDeadline)
        #expect(entryStructureWasRestored)
        #expect(restorationWasExplicitlySelected)
    }

    @Test func structureSettlingAtTwoPointFiveSecondsConfirmsUnderTheMeasuredDefaultDeadline() {
        let fixture = viewFixture(
            entry: .controls,
            title: "[100%]",
            behavior: .switchesStructure,
            menuRevealAfterPolls: 0,
            viewSettleDelay: 2.5
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            runtime: fixture.runtime
        )

        let confirmed: Bool
        if case .ready = result {
            confirmed = true
        } else {
            confirmed = false
        }
        // Mutation: restore `viewConfirmationTimeout` to its former 1.5 s.
        #expect(confirmed)
    }

    @Test func structureDeadlineReportsTheFreshClassifierCounts() {
        let fixture = viewFixture(
            entry: .controls,
            title: "[100%]",
            behavior: .neverChanges,
            menuRevealAfterPolls: 0,
            deadlineSnapshotAddsSecondTable: true
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            menuAppearanceTimeout: 0.025,
            confirmationTimeout: 0.025,
            runtime: fixture.runtime
        )

        let carriesDeadlineObservation: Bool
        if case let .refused(.viewStructureDidNotConfirm(.editor, observed), restoration: _) = result {
            carriesDeadlineObservation = observed.tableCount == 2
                && observed.rowCount == 2
                && observed.describedSliderCount == 0
                && observed.waitedMilliseconds >= 20
        } else {
            carriesDeadlineObservation = false
        }
        // Mutation: return the pre-deadline poll instead of the fresh snapshot.
        #expect(carriesDeadlineObservation)
    }

    @Test func testIssue862ForwardViewCannotPressATransientWindowsSwitcher() {
        let f = viewFixture(entry: .editor, title: "편집기", behavior: .switchesStructure,
                            menuRevealAfterPolls: 0, viewSettleDelay: 0)
        var lookups = 0
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .controls, in: f.window, windowRefresher: {
                lookups += 1
                // The last switcher lookup alone sees a different editor.
                return lookups == 4 ? f.builder.element(918) : f.window
            }, allowingChanges: { true }, runtime: f.runtime)
        #expect(lookups >= 4)
        #expect(f.switcherActionElementIDs.value.isEmpty)
        #expect(f.menuItemActions.value.isEmpty)
        if case .ready = result { Issue.record("A replacement supplied the View switcher") }
    }

    @Test func viewSessionRebindsTheWindowAndSwitcherAfterAViewRerender() {
        let fixture = viewFixture(
            entry: .controls,
            title: "[100%]",
            behavior: .switchesStructure,
            menuRevealAfterPolls: 0,
            replacesWindowAndSwitcherOnSelection: true,
            viewSettleDelay: 0
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            windowRefresher: fixture.windowRefresher,
            runtime: fixture.runtime
        )
        let session: ControlsViewBooleanParameterWriter.ViewSession?
        if case let .ready(ready) = result {
            session = ready
        } else {
            session = nil
        }
        let prepared = session != nil
        #expect(prepared)
        guard let session else { return }

        let restoration = session.restore()
        let switcherPresses = fixture.switcherActionElementIDs.value
        let reboundSwitcherWasPressed = switcherPresses == [
            fixture.builder.elementID(fixture.originalSwitcher),
            fixture.builder.elementID(fixture.refreshedSwitcher),
        ]
        let staleSwitcherWasNotReused = !switcherPresses.dropFirst().contains(
            fixture.builder.elementID(fixture.originalSwitcher)
        )
        let restored = restoration.confirmed
        // Mutation: retain the original switcher/window in ViewSession.
        #expect(reboundSwitcherWasPressed)
        #expect(staleSwitcherWasNotReused)
        #expect(restored)
    }

    @Test func confirmedSwitchRestoresTheStructuralEntryView() {
        let fixture = viewFixture(entry: .controls, title: "[100%]", behavior: .switchesStructure)
        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            runtime: fixture.runtime
        )
        let session: ControlsViewBooleanParameterWriter.ViewSession?
        if case let .ready(ready) = result {
            session = ready
        } else {
            session = nil
        }
        let prepared = session != nil
        #expect(prepared)
        guard let session else { return }

        let restoration = session.restore()
        let restorationConfirmed = restoration.confirmed
        let restoredControlsStructure = controlsStructureIsPresent(fixture)
        let selectedEditor = fixture.editorSelections.value == 1
        let restoredControls = fixture.controlsSelections.value == 1
        #expect(restorationConfirmed)
        #expect(restoredControlsStructure)
        #expect(selectedEditor)
        #expect(restoredControls)
    }

    @Test func unconfirmedSwitchRestoresTheStructuralEntryView() {
        let fixture = viewFixture(
            entry: .controls,
            title: "[100%]",
            behavior: .becomesUnconfirmedThenControlsRestores,
            // A rowless table proves neither view. Without a table the
            // structure would identify Editor, even with no sliders.
            menuRevealAfterPolls: 0,
            viewSettleDelay: 0
        )

        let result = ControlsViewBooleanParameterWriter.prepareView(
            .editor,
            in: fixture.window,
            confirmationTimeout: 0.025,
            runtime: fixture.runtime
        )

        guard case let .refused(.viewStructureDidNotConfirm(.editor, missing), restoration: .some(restoration)) = result else {
            Issue.record("The missing editor structure must trigger a restoration")
            return
        }
        #expect(fixture.editorSelections.value == 1)
        #expect(missing.tableCount == 1)
        #expect(missing.rowCount == 0)
        #expect(missing.describedSliderCount == 0)
        #expect(restoration.attempted)
        #expect(restoration.confirmed)
        let restoredControlsStructure = controlsStructureIsPresent(fixture)
        let attemptedCompensatingControlsSelection = fixture.controlsSelections.value == 1
        #expect(restoredControlsStructure)
        #expect(attemptedCompensatingControlsSelection)
    }

    @Test func compressorCatalogExposesOnlyTheTwoMeasuredCheckboxWrites() {
        let compressor = try! #require(
            StockPluginCatalog.entry(id: "logic.stock.effect.compressor")
        )
        let booleans = compressor.parameters.filter {
            $0.writeMethod == "ax_controls_view_checkbox_press"
        }
        let names = Set(booleans.map(\.displayName))
        let measuredNames = names == ["Limiter On", "Auto Release"]
        let allHaveLiveEvidence = booleans.allSatisfy {
            $0.availabilityState == .verified
                && $0.provenance.observedAt?.hasPrefix("2026-09-02") == true
                && !$0.provenance.evidence.isEmpty
        }
        #expect(measuredNames)
        #expect(allHaveLiveEvidence)
    }

    private enum ViewFixtureBehavior {
        case switchesStructure
        case neverChanges
        case becomesUnconfirmedThenControlsRestores
    }

    private enum ViewFixtureReadFailure {
        case switcherCensus
        case switcherDescription
        case sliderCensus
        case sliderCensusInvalidOnce
        case sliderCensusInvalidAlways
        case sliderDescription
        case menuItemCensus
        case tableCensus
    }

    private struct ViewFixture {
        let builder: FakeAXRuntimeBuilder
        let window: AXUIElement
        let originalSwitcher: AXUIElement
        let refreshedSwitcher: AXUIElement
        let windowRefresher: () -> AXUIElement?
        let controlsTable: AXUIElement
        let controlsSelections: MutableBox<Int>
        let editorSelections: MutableBox<Int>
        let switcherActions: MutableBox<[String]>
        let switcherActionElementIDs: MutableBox<[Int]>
        let menuItemActions: MutableBox<[String]>
        let menuCensusPolls: MutableBox<Int>
        let windowStructureCensuses: MutableBox<Int>
        let runtime: AXHelpers.Runtime
    }

    private func viewFixture(
        entry: ControlsViewBooleanParameterWriter.PluginWindowView,
        title: String,
        behavior: ViewFixtureBehavior,
        menuRevealAfterPolls: Int? = 3,
        menuReadFailure: AXHelpers.AXStatusError? = nil,
        readFailure: ViewFixtureReadFailure? = nil,
        menuItemEnabledReadFails: Bool = false,
        includeControlsTableBesideEditor: Bool = false,
        additionalSliderDescriptionFailure: Bool = false,
        additionalSwitcherDescriptionFailure: Bool = false,
        allDescriptionReadsFail: Bool = false,
        deadlineSnapshotAddsSecondTable: Bool = false,
        replacesWindowAndSwitcherOnSelection: Bool = false,
        viewSettleDelay: TimeInterval = 0.5
    ) -> ViewFixture {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(900)
        let window = builder.element(901)
        let switcher = builder.element(902)
        let menu = builder.element(903)
        let controlsMenuItem = builder.element(904)
        let editorMenuItem = builder.element(905)
        let editorSlider = builder.element(906)
        let additionalSlider = builder.element(916)
        let additionalSwitcher = builder.element(917)
        let refreshedWindow = builder.element(918)
        let refreshedSwitcher = builder.element(919)
        let deadlineSnapshotTable = builder.element(920)
        let unsettledTable = builder.element(921)
        let controlsTable = builder.element(907)
        let controlsRow = builder.element(908)
        let controlsLabelCell = builder.element(909)
        let controlsLabel = builder.element(911)
        let controlsCheckbox = builder.element(912)
        let controlsHeadingRow = builder.element(913)
        let controlsHeadingCell = builder.element(914)
        let controlsHeadingLabel = builder.element(915)
        let controlsSelections = MutableBox(0)
        let editorSelections = MutableBox(0)
        let switcherActions = MutableBox<[String]>([])
        let switcherActionElementIDs = MutableBox<[Int]>([])
        let menuItemActions = MutableBox<[String]>([])
        let menuCensusPolls = MutableBox(0)
        let menuOpen = MutableBox(false)
        let menuVisible = MutableBox(false)
        let pendingWindowChildren = MutableBox<(children: [AXUIElement], settlesAt: Date)?>(nil)
        let currentWindow = MutableBox(window)
        let sliderChildrenReadCount = MutableBox(0)
        let tableChildrenReadCount = MutableBox(0)
        let windowChildrenReadCount = MutableBox(0)
        let postPickWindowReadCount = MutableBox(0)
        let windowStructureCensuses = MutableBox(0)
        let statusFailure = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        let invalidElementFailure = AXHelpers.AXStatusError(raw: AXError.invalidUIElement.rawValue)

        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(switcher, kAXMenuButtonRole as String)
        builder.setAttribute(switcher, kAXDescriptionAttribute as String, "보기")
        builder.setAttribute(switcher, kAXTitleAttribute as String, title)
        builder.setRole(refreshedWindow, kAXWindowRole as String)
        builder.setRole(refreshedSwitcher, kAXMenuButtonRole as String)
        builder.setAttribute(refreshedSwitcher, kAXDescriptionAttribute as String, "보기")
        builder.setAttribute(refreshedSwitcher, kAXTitleAttribute as String, title)
        builder.setRole(deadlineSnapshotTable, kAXTableRole as String)
        builder.setRole(unsettledTable, kAXTableRole as String)
        builder.setChildren(unsettledTable, [])
        builder.setAttribute(unsettledTable, kAXRowsAttribute as String, [AXUIElement]())
        if additionalSwitcherDescriptionFailure {
            builder.setRole(additionalSwitcher, kAXMenuButtonRole as String)
        }
        builder.setRole(menu, kAXMenuRole as String)
        builder.setRole(controlsMenuItem, kAXMenuItemRole as String)
        builder.setAttribute(controlsMenuItem, kAXTitleAttribute as String, "컨트롤")
        builder.setAttribute(controlsMenuItem, kAXEnabledAttribute as String, true)
        builder.setRole(editorMenuItem, kAXMenuItemRole as String)
        builder.setAttribute(editorMenuItem, kAXTitleAttribute as String, "편집기")
        builder.setAttribute(editorMenuItem, kAXEnabledAttribute as String, true)
        builder.setChildren(menu, [controlsMenuItem, editorMenuItem])

        builder.setRole(editorSlider, kAXSliderRole as String)
        builder.setAttribute(editorSlider, kAXDescriptionAttribute as String, "Threshold")
        if additionalSliderDescriptionFailure || allDescriptionReadsFail {
            builder.setRole(additionalSlider, kAXSliderRole as String)
        }
        builder.setRole(controlsTable, kAXTableRole as String)
        builder.setRole(controlsRow, kAXRowRole as String)
        builder.setRole(controlsLabelCell, kAXCellRole as String)
        builder.setRole(controlsLabel, kAXStaticTextRole as String)
        builder.setRole(controlsCheckbox, kAXCheckBoxRole as String)
        builder.setAttribute(controlsLabel, kAXValueAttribute as String, "Limiter On")
        builder.setAttribute(controlsCheckbox, kAXValueAttribute as String, false)
        builder.setChildren(controlsLabelCell, [controlsLabel, controlsCheckbox])
        builder.setChildren(controlsRow, [controlsLabelCell])
        builder.setRole(controlsHeadingRow, kAXRowRole as String)
        builder.setRole(controlsHeadingCell, kAXCellRole as String)
        builder.setRole(controlsHeadingLabel, kAXStaticTextRole as String)
        builder.setAttribute(controlsHeadingLabel, kAXValueAttribute as String, "Dynamics")
        builder.setChildren(controlsHeadingCell, [controlsHeadingLabel])
        builder.setChildren(controlsHeadingRow, [controlsHeadingCell])
        builder.setChildren(controlsTable, [controlsHeadingRow, controlsRow])
        builder.setAttribute(controlsTable, kAXRowsAttribute as String, [controlsHeadingRow, controlsRow])

        let slidersBeforeEditor = additionalSliderDescriptionFailure || allDescriptionReadsFail
            ? [additionalSlider]
            : []
        let switchers = additionalSwitcherDescriptionFailure ? [additionalSwitcher, switcher] : [switcher]
        let editorChildren = includeControlsTableBesideEditor
            ? switchers + slidersBeforeEditor + [editorSlider, controlsTable]
            : switchers + slidersBeforeEditor + [editorSlider]
        let controlsChildren = switchers + slidersBeforeEditor + [controlsTable]
        let refreshedEditorChildren = [refreshedSwitcher] + slidersBeforeEditor + [editorSlider]
        let refreshedControlsChildren = [refreshedSwitcher] + slidersBeforeEditor + [controlsTable]
        builder.setChildren(
            window,
            entry == .editor ? editorChildren : controlsChildren
        )
        builder.setChildren(
            refreshedWindow,
            entry == .editor ? refreshedEditorChildren : refreshedControlsChildren
        )

        let controlsKey = builder.elementID(controlsMenuItem)
        let editorKey = builder.elementID(editorMenuItem)
        let switcherKey = builder.elementID(switcher)
        let controlsCheckboxKey = builder.elementID(controlsCheckbox)
        let runtime = builder.makeAXRuntime(
            appElement: app,
            attributeValueResultHandler: { element, attribute in
                if allDescriptionReadsFail,
                   attribute == (kAXDescriptionAttribute as String) {
                    return .failure(statusFailure)
                }
                if readFailure == .switcherDescription,
                   CFEqual(element, switcher),
                   attribute == (kAXDescriptionAttribute as String) {
                    return .failure(statusFailure)
                }
                if additionalSwitcherDescriptionFailure,
                   CFEqual(element, additionalSwitcher),
                   attribute == (kAXDescriptionAttribute as String) {
                    return .failure(statusFailure)
                }
                if additionalSliderDescriptionFailure,
                   CFEqual(element, additionalSlider),
                   attribute == (kAXDescriptionAttribute as String) {
                    return .failure(statusFailure)
                }
                if readFailure == .sliderDescription,
                   CFEqual(element, editorSlider),
                   attribute == (kAXDescriptionAttribute as String) {
                    return .failure(statusFailure)
                }
                if readFailure == .menuItemCensus,
                   (CFEqual(element, controlsMenuItem) || CFEqual(element, editorMenuItem)),
                   attribute == (kAXTitleAttribute as String) {
                    return .failure(statusFailure)
                }
                if menuItemEnabledReadFails,
                   (CFEqual(element, controlsMenuItem) || CFEqual(element, editorMenuItem)),
                   attribute == (kAXEnabledAttribute as String) {
                    return .failure(statusFailure)
                }
                return nil
            },
            childrenHandler: { element in
                if CFEqual(element, window),
                   let pending = pendingWindowChildren.value,
                   Date() >= pending.settlesAt {
                    builder.setChildren(window, pending.children)
                    pendingWindowChildren.value = nil
                }
                if (CFEqual(element, switcher) || CFEqual(element, refreshedSwitcher)),
                   menuOpen.value, menuVisible.value {
                    return [menu]
                }
                return nil
            },
            childrenResultHandler: { element in
                if CFEqual(element, window) || CFEqual(element, refreshedWindow) {
                    windowStructureCensuses.value += 1
                }
                if CFEqual(element, window),
                   let pending = pendingWindowChildren.value,
                   Date() >= pending.settlesAt {
                    builder.setChildren(window, pending.children)
                    pendingWindowChildren.value = nil
                }
                if readFailure == .switcherCensus, CFEqual(element, window) {
                    windowChildrenReadCount.value += 1
                    if windowChildrenReadCount.value == 2 {
                        return .failure(statusFailure)
                    }
                }
                if deadlineSnapshotAddsSecondTable,
                   CFEqual(element, window),
                   editorSelections.value > 0 {
                    postPickWindowReadCount.value += 1
                    // The post-pick classifier reads the window twice (sliders,
                    // then tables). Change the tree only for the fresh
                    // deadline census, after that poll is complete.
                    if postPickWindowReadCount.value == 3 {
                        builder.setChildren(window, controlsChildren + [deadlineSnapshotTable])
                    }
                }
                if readFailure == .sliderCensus, CFEqual(element, editorSlider) {
                    sliderChildrenReadCount.value += 1
                    if sliderChildrenReadCount.value == 1 {
                        return .failure(statusFailure)
                    }
                }
                if (readFailure == .sliderCensusInvalidOnce
                    || readFailure == .sliderCensusInvalidAlways),
                   CFEqual(element, editorSlider) {
                    sliderChildrenReadCount.value += 1
                    if readFailure == .sliderCensusInvalidAlways || sliderChildrenReadCount.value == 1 {
                        return .failure(invalidElementFailure)
                    }
                }
                if readFailure == .tableCensus, CFEqual(element, controlsTable) {
                    tableChildrenReadCount.value += 1
                    if tableChildrenReadCount.value == 2 {
                        return .failure(statusFailure)
                    }
                }
                guard (CFEqual(element, switcher) || CFEqual(element, refreshedSwitcher)),
                      menuOpen.value else { return nil }
                if let menuReadFailure {
                    return .failure(menuReadFailure)
                }
                guard let revealAfterPolls = menuRevealAfterPolls else {
                    return .success([])
                }
                if menuCensusPolls.value < max(0, revealAfterPolls) {
                    menuCensusPolls.value += 1
                    return .success([])
                }
                menuVisible.value = true
                return .success([menu])
            },
            setAttributeHandler: nil,
            performActionHandler: { element, action in
                let key = builder.elementID(element)
                if key == switcherKey || key == builder.elementID(refreshedSwitcher) {
                    switcherActions.value.append(action)
                    switcherActionElementIDs.value.append(key)
                    guard action == (kAXPressAction as String) else { return false }
                    // After the first selection the old switcher models a
                    // stale AXUIElement: it cannot reveal the current menu.
                    if replacesWindowAndSwitcherOnSelection,
                       key == switcherKey,
                       CFEqual(currentWindow.value, refreshedWindow) {
                        return false
                    }
                    menuOpen.value = true
                    menuVisible.value = false
                    menuCensusPolls.value = 0
                    return true
                }
                if key == controlsCheckboxKey, action == (kAXPressAction as String) {
                    let current = (builder.attributeValue(
                        controlsCheckbox,
                        kAXValueAttribute as String
                    ) as? NSNumber)?.boolValue ?? false
                    builder.setAttribute(
                        controlsCheckbox,
                        kAXValueAttribute as String,
                        !current
                    )
                    return true
                }
                guard key == editorKey || key == controlsKey else { return true }
                menuItemActions.value.append(action)
                guard action == (kAXPickAction as String) else { return false }
                menuOpen.value = false
                menuVisible.value = false
                switch key {
                case editorKey:
                    editorSelections.value += 1
                    if replacesWindowAndSwitcherOnSelection {
                        builder.setChildren(refreshedWindow, refreshedEditorChildren)
                        currentWindow.value = refreshedWindow
                        return true
                    }
                    switch behavior {
                    case .switchesStructure:
                        pendingWindowChildren.value = (
                            children: editorChildren,
                            settlesAt: Date().addingTimeInterval(max(0, viewSettleDelay))
                        )
                    case .neverChanges:
                        break
                    case .becomesUnconfirmedThenControlsRestores:
                        pendingWindowChildren.value = (
                            children: [switcher, unsettledTable],
                            settlesAt: Date().addingTimeInterval(max(0, viewSettleDelay))
                        )
                    }
                case controlsKey:
                    controlsSelections.value += 1
                    if replacesWindowAndSwitcherOnSelection {
                        builder.setChildren(refreshedWindow, refreshedControlsChildren)
                        currentWindow.value = refreshedWindow
                        return true
                    }
                    switch behavior {
                    case .switchesStructure, .becomesUnconfirmedThenControlsRestores:
                        pendingWindowChildren.value = (
                            children: controlsChildren,
                            settlesAt: Date().addingTimeInterval(max(0, viewSettleDelay))
                        )
                    case .neverChanges:
                        break
                    }
                default:
                    break
                }
                return true
            }
        )
        return ViewFixture(
            builder: builder,
            window: window,
            originalSwitcher: switcher,
            refreshedSwitcher: refreshedSwitcher,
            windowRefresher: { currentWindow.value },
            controlsTable: controlsTable,
            controlsSelections: controlsSelections,
            editorSelections: editorSelections,
            switcherActions: switcherActions,
            switcherActionElementIDs: switcherActionElementIDs,
            menuItemActions: menuItemActions,
            menuCensusPolls: menuCensusPolls,
            windowStructureCensuses: windowStructureCensuses,
            runtime: runtime
        )
    }

    private func controlsStructureIsPresent(_ fixture: ViewFixture) -> Bool {
        let visibleTables = AXHelpers.censusDescendant(
            of: fixture.window,
            role: kAXTableRole,
            maxDepth: 8,
            runtime: fixture.runtime
        ).matches
        let describedSliders = AXHelpers.censusDescendant(
            of: fixture.window,
            role: kAXSliderRole,
            maxDepth: 8,
            runtime: fixture.runtime
        ).matches.filter { slider in
            let description = AXHelpers.getDescription(slider, runtime: fixture.runtime) ?? ""
            return !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return visibleTables.count == 1
            && visibleTables.first == fixture.controlsTable
            && describedSliders.isEmpty
    }

    private func fixture(
        label: String?,
        controlRoles: [String],
        axRowsReadStatus: Int32? = nil,
        axRowsMalformed: Bool = false,
        roleReadFailureElementIDs: Set<Int> = []
    ) -> (builder: FakeAXRuntimeBuilder, window: AXUIElement, runtime: AXHelpers.Runtime) {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(100)
        let table = builder.element(101)
        let row = builder.element(102)
        let labelCell = builder.element(103)

        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(table, kAXTableRole as String)
        builder.setRole(row, kAXRowRole as String)
        builder.setRole(labelCell, kAXCellRole as String)
        if let label {
            let text = builder.element(105)
            builder.setRole(text, kAXStaticTextRole as String)
            builder.setAttribute(text, kAXValueAttribute as String, label)
        }
        let controls = controlRoles.enumerated().map { offset, role -> AXUIElement in
            let control = builder.element(110 + offset)
            builder.setRole(control, role)
            builder.setAttribute(control, kAXValueAttribute as String, 0)
            return control
        }
        let labelContents: [AXUIElement]
        if label == nil {
            labelContents = controls
        } else {
            labelContents = [builder.element(105)] + controls
        }
        builder.setChildren(labelCell, labelContents)
        builder.setChildren(row, [labelCell])
        builder.setChildren(table, [row])
        builder.setAttribute(table, kAXRowsAttribute as String, axRowsMalformed ? "not an AX element array" : [row])
        builder.setChildren(window, [table])
        let runtime = builder.makeAXRuntime(
            appElement: builder.element(99),
            attributeValueResultHandler: { element, attribute in
                if attribute == (kAXRoleAttribute as String),
                   roleReadFailureElementIDs.contains(where: {
                       CFEqual(element, builder.element($0))
                   }) {
                    return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                }
                guard let axRowsReadStatus,
                      builder.elementID(element) == builder.elementID(table),
                      attribute == (kAXRowsAttribute as String) else {
                    return nil
                }
                return .failure(AXHelpers.AXStatusError(raw: axRowsReadStatus))
            },
            setAttributeHandler: nil,
            performActionHandler: nil
        )
        return (builder, window, runtime)
    }
}
