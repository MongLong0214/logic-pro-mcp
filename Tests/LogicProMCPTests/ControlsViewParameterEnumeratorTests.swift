@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite("ADR-018 Controls-view parameter enumerator")
struct ControlsViewParameterEnumeratorTests {
    @Test func rowObservationsPreserveExactSupportedAXValueScalars() throws {
        let stringFixture = makeControlsFixture()
        let booleanFixture = makeControlsFixture()
        booleanFixture.builder.setAttribute(
            booleanFixture.builder.element(90_102),
            kAXValueAttribute as String,
            true
        )
        let numberFixture = makeControlsFixture()
        numberFixture.builder.setAttribute(
            numberFixture.builder.element(90_122),
            kAXValueAttribute as String,
            5_000.0
        )

        let stringResult = try #require(ControlsViewParameterEnumerator.enumerate(
            in: stringFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: stringFixture.runtime
        ))
        let booleanResult = try #require(ControlsViewParameterEnumerator.enumerate(
            in: booleanFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: booleanFixture.runtime
        ))
        let numberResult = try #require(ControlsViewParameterEnumerator.enumerate(
            in: numberFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: numberFixture.runtime
        ))

        #expect(stringResult.rowObservations[7].observedRawValue == .string("50.0 %"))
        #expect(booleanResult.rowObservations[0].observedRawValue == .boolean(true))
        #expect(numberResult.rowObservations[1].observedRawValue == .number(5_000.0))
    }

    @Test func unsupportedAXValueShapeCannotClaimReadableScalarEvidence() throws {
        let fixture = makeControlsFixture()
        fixture.builder.setAttribute(
            fixture.builder.element(90_102),
            kAXValueAttribute as String,
            ["not", "a", "scalar"]
        )

        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        #expect(result.rowObservations[0].observedRawValue == nil)
        #expect(result.rowObservations[0].classification == .parameter(
            controlRole: .checkBox,
            valueIsReadable: false
        ))
    }

    @Test func signedIntegerAXValuePreservesItsExactJSONRepresentation() throws {
        let fixture = makeControlsFixture()
        fixture.builder.setAttribute(
            fixture.builder.element(90_102),
            kAXValueAttribute as String,
            Int64.max
        )

        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))
        let raw = try #require(result.rowObservations[0].observedRawValue?.jsonValue as? Int64)

        #expect(raw == Int64.max)
        let data = try JSONSerialization.data(withJSONObject: ["value": raw])
        #expect(String(decoding: data, as: UTF8.self).contains("9223372036854775807"))
    }

    @Test func unsignedIntegerAXValuePreservesItsExactJSONRepresentation() throws {
        let fixture = makeControlsFixture()
        fixture.builder.setAttribute(
            fixture.builder.element(90_102),
            kAXValueAttribute as String,
            UInt64.max
        )

        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))
        let raw = try #require(result.rowObservations[0].observedRawValue?.jsonValue as? UInt64)

        #expect(raw == UInt64.max)
        let data = try JSONSerialization.data(withJSONObject: ["value": raw])
        #expect(String(decoding: data, as: UTF8.self).contains("18446744073709551615"))
    }

    @Test func decimalNumberWithoutAnExactBinaryRepresentationIsRefused() throws {
        let fixture = makeControlsFixture()
        let control = fixture.builder.element(90_102)
        let runtime = fixture.builder.makeAXRuntime(
            attributeValueResultHandler: { element, attribute in
                guard CFEqual(element, control),
                      attribute == (kAXValueAttribute as String) else {
                    return nil
                }
                return .success(NSDecimalNumber(string: "0.1"))
            },
            setAttributeHandler: nil,
            performActionHandler: nil
        )

        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: runtime
        ))

        #expect(result.rowObservations[0].observedRawValue == nil)
        #expect(result.rowObservations[0].classification == .parameter(
            controlRole: .checkBox,
            valueIsReadable: false
        ))
    }

    @Test func nonfiniteAXValuesAreRefused() throws {
        for value in [Double.nan, Double.infinity, -Double.infinity] {
            let fixture = makeControlsFixture()
            fixture.builder.setAttribute(
                fixture.builder.element(90_102),
                kAXValueAttribute as String,
                value
            )

            let result = try #require(ControlsViewParameterEnumerator.enumerate(
                in: fixture.window,
                buildFingerprint: "Logic-12.x",
                runtime: fixture.runtime
            ))

            #expect(result.rowObservations[0].observedRawValue == nil)
            #expect(result.rowObservations[0].classification == .parameter(
                controlRole: .checkBox,
                valueIsReadable: false
            ))
        }
    }

    @Test func dynamicRawValueDoesNotChangeManifestIdentity() throws {
        let beforeFixture = makeControlsFixture()
        beforeFixture.builder.setAttribute(
            beforeFixture.builder.element(90_102),
            kAXValueAttribute as String,
            0.25
        )
        let afterFixture = makeControlsFixture()
        afterFixture.builder.setAttribute(
            afterFixture.builder.element(90_102),
            kAXValueAttribute as String,
            0.75
        )

        let before = try #require(ControlsViewParameterEnumerator.enumerate(
            in: beforeFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: beforeFixture.runtime
        ))
        let after = try #require(ControlsViewParameterEnumerator.enumerate(
            in: afterFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: afterFixture.runtime
        ))

        #expect(before.rowObservations[0].observedRawValue == .number(0.25))
        #expect(after.rowObservations[0].observedRawValue == .number(0.75))
        #expect(before.manifest.uiSignatureFingerprint == after.manifest.uiSignatureFingerprint)
        #expect(before.manifest.manifestFingerprint == after.manifest.manifestFingerprint)
    }

    @Test func duplicatePhysicalEmptyCellsAcrossRowsCannotMintSeparateObservations() {
        let fixture = makeControlsFixture(
            duplicateCellSourceIndex: 6,
            emptyCellIndexes: [6, 7]
        )

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
    }

    @Test func duplicatePhysicalLabelsAcrossRowsCannotMintDistinctParameterReferences() {
        let fixture = makeControlsFixture(duplicateLabelSourceIndex: 6)

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
    }

    @Test func duplicatePhysicalControlsAcrossRowsCannotMintDistinctParameterReferences() {
        let fixture = makeControlsFixture(duplicateControlSourceIndex: 6)

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
    }

    @Test func duplicatePhysicalRowsCannotMintDistinctParameterReferences() {
        let fixture = makeControlsFixture(duplicateRowIndex: 7)

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
    }

    @Test func changingPhysicalRowListCannotProduceACompleteManifest() {
        let fixture = makeControlsFixture(rowListMutation: .dropLast)

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.rowListReadCounter?.current == 2)
    }

    @Test func replacingAPhysicalRowDuringEnumerationCannotProduceACompleteManifest() {
        let fixture = makeControlsFixture(rowListMutation: .replace(index: 7))

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.rowListReadCounter?.current == 2)
    }

    @Test func reorderingPhysicalRowsDuringEnumerationCannotProduceACompleteManifest() {
        let fixture = makeControlsFixture(rowListMutation: .swap(6, 7))

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.rowListReadCounter?.current == 2)
    }

    @Test func replacingAPhysicalCellAfterTheRowScanCannotProduceACompleteManifest() {
        let fixture = makeControlsFixture(
            rowStructureMutation: .replaceCell(rowIndex: 7)
        )

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.rowStructureReadCounter?.current == 4)
    }

    @Test func replacingAPhysicalLabelInsideAStableCellCannotProduceACompleteManifest() {
        let fixture = makeControlsFixture(
            cellContentMutation: .replaceLabel(rowIndex: 7)
        )

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.cellContentReadCounter?.current == 7)
    }

    @Test func replacingAPhysicalControlInsideAStableCellCannotProduceACompleteManifest() {
        let fixture = makeControlsFixture(
            cellContentMutation: .replaceControl(rowIndex: 7)
        )

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.cellContentReadCounter?.current == 7)
    }

    @Test func movingTheSamePhysicalEndpointsBetweenStableCellsCannotProduceACompleteManifest() {
        let fixture = makeControlsFixture(
            cellBinding: .separateLabelAndControl(rowIndex: 7),
            cellContentMutation: .pairSeparatedEndpoints(rowIndex: 7)
        )

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.cellAssociationReadCounters.map { $0.current } == [7, 7])
    }

    @Test func traversalDepthBoundaryRefusesInsteadOfHidingANestedControl() {
        let fixture = makeControlsFixture(depthBoundaryIndex: 7)
        let result = ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )

        #expect(result == nil)
    }

    @Test func emptyTraversalDepthBoundaryRemainsACompleteLeaf() throws {
        let fixture = makeControlsFixture(
            depthBoundaryIndex: 7,
            depthBoundaryChildren: .empty
        )

        #expect(try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )).manifest.parameters.count == 16)
    }

    @Test(arguments: [AXError.attributeUnsupported, AXError.noValue])
    func definitiveAbsenceAtTraversalDepthBoundaryRemainsACompleteLeaf(_ error: AXError) throws {
        let fixture = makeControlsFixture(
            depthBoundaryIndex: 7,
            depthBoundaryChildren: .readError(error)
        )

        #expect(try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )).manifest.parameters.count == 16)
    }

    @Test func unreadableTraversalDepthBoundaryRefusesTheManifest() {
        let fixture = makeControlsFixture(
            depthBoundaryIndex: 7,
            depthBoundaryChildren: .boundaryReadError(.failure)
        )

        #expect(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ) == nil)
        #expect(fixture.depthBoundaryReadFailure?.readCount == 2)
    }

    @Test func definitiveLeafChildAbsenceDoesNotMakeTheCompleteTreeUnreadable() {
        for error in [AXError.attributeUnsupported, AXError.noValue] {
            let fixture = makeControlsFixture(leafChildrenReadError: error)
            #expect(ControlsViewParameterEnumerator.enumerate(
                in: fixture.window,
                buildFingerprint: "Logic-12.x",
                runtime: fixture.runtime
            ) != nil, "AXChildren status \(error.rawValue)")
        }
    }

    @Test func aLabelIsNamedWithoutItsColonAndOnlyTheChineseColonIsRewritten() {
        for (shown, name, canonical) in [
            ("Gain:", "Gain", "Gain:"), ("Gain\u{A0}:", "Gain", "Gain\u{A0}:"), ("Gain :", "Gain", "Gain :"),
            ("Gain\u{FF1A}", "Gain", "Gain:"), ("Gain", "Gain", "Gain"), ("-", "-", "-"), ("-\u{FF1A}", "-", "-:"),
        ] {
            #expect(ParameterLabel.name(shown) == name)
            #expect(ParameterLabel.canonical(shown) == canonical)
        }
    }

    @Test(arguments: ["\u{A0}:", "\u{FF1A}"])
    func theColonOfTheLanguageChangesNoName(colon: String) throws {
        func manifest(_ rows: [RowFixture]) throws -> ControlsViewParameterEnumerator.Result {
            let f = makeControlsFixture(rows: rows)
            return try #require(ControlsViewParameterEnumerator.enumerate(
                in: f.window, buildFingerprint: "Logic-13.x", runtime: f.runtime))
        }
        let english = try manifest(measuredRows)
        let other = try manifest(measuredRows.map { row in
            var row = row
            row.label = row.label.replacingOccurrences(of: ":", with: colon)
            return row
        })
        #expect(other.manifest.parameters.map(\.name) == english.manifest.parameters.map(\.name))
        // Compared internally, a page of another language is the page that was pinned in English.
        #expect(english.manifest.commonSignatureFingerprint == english.manifest.uiSignatureFingerprint)
        #expect(other.manifest.commonSignatureFingerprint == english.manifest.uiSignatureFingerprint)
        guard colon == "\u{FF1A}" else {
            // French replies stay as they are: the label as Logic shows it.
            #expect(other.rowObservations.first?.observedLabel == "Sync\u{A0}:")
            return
        }
        #expect(other.manifest.uiSignatureFingerprint == english.manifest.uiSignatureFingerprint)
        #expect(other.rowObservations.map(\.observedLabel) == english.rowObservations.map(\.observedLabel))
    }

    @Test func manifestUsesTheMeasuredRaumRowsRolesAndReadbacks() throws {
        let fixture = makeControlsFixture()
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))
        let manifest = result.manifest

        #expect(manifest.provider == .controlsViewAX)
        #expect(manifest.parameters.map(\.name) == [
            "Sync", "Predelay", "Feedback", "Low Cut", "High Cut", "Mix",
            "MixLock", "Mode", "Diffusion", "Size", "Decay", "Density",
            "Modulation", "Damp", "Reverb", "Freeze",
        ])
        #expect(manifest.parameters.map(\.index) == [
            0, 1, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17,
        ])
        #expect(manifest.parameters.map(\.controlRole) == [
            .checkBox, .slider, .slider, .slider, .slider, .slider,
            .checkBox, .slider, .slider, .slider, .slider, .slider,
            .slider, .slider, .slider, .popUpButton,
        ])
        #expect(result.rowObservations.map(\.valueDescription) == measuredRows.map {
            $0.valueDescription.flatMap(trimmed)
        })
        #expect(result.rowObservations.map(\.valueIsSettable) == measuredRows.map(\.valueSettable))

        let allProducedParametersAreReadbackOnly = manifest.parameters.allSatisfy {
            $0.valueKind == .normalizedReadbackOnly
        }
        #expect(allProducedParametersAreReadbackOnly)
    }

    @Test func placeholderLabelsAreRefusedForTheirLabelsNotTheirSliders() throws {
        let fixture = makeControlsFixture()
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        #expect(result.rowObservations[2].controlRoles == ["AXSlider"])
        #expect(result.rowObservations[3].controlRoles == ["AXSlider"])
        #expect(result.rowObservations[2].classification == .refusedPlaceholderLabel)
        #expect(result.rowObservations[3].classification == .refusedPlaceholderLabel)
        let emittedNames = result.manifest.parameters.map(\.name)
        let emitsPlaceholder = emittedNames.contains("-")
        #expect(!emitsPlaceholder)
        let feedback = try #require(result.manifest.parameters.first { $0.name == "Feedback" })
        #expect(feedback.index == 4)
    }

    @Test func checkboxPopupAndRadioRowsAreAddressableParametersWithTheirRoles() throws {
        var rows = measuredRows
        rows[0].controlRole = .radioButton
        let fixture = makeControlsFixture(rows: rows)
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        let sync = try #require(result.manifest.parameters.first { $0.name == "Sync" })
        let mixLock = try #require(result.manifest.parameters.first { $0.name == "MixLock" })
        let freeze = try #require(result.manifest.parameters.first { $0.name == "Freeze" })
        #expect(sync.controlRole == .radioButton)
        #expect(mixLock.controlRole == .checkBox)
        #expect(freeze.controlRole == .popUpButton)
    }

    @Test func absentControlValueIsRecordedAsUnsupportedNotReadbackCapable() throws {
        var rows = measuredRows
        rows[1].value = nil
        rows[1].valueDescription = nil
        let fixture = makeControlsFixture(rows: rows)
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        let predelay = try #require(result.manifest.parameters.first { $0.name == "Predelay" })
        #expect(predelay.controlRole == .slider)
        #expect(predelay.valueKind == .unsupported)
        #expect(result.rowObservations[1].classification == .parameter(
            controlRole: .slider,
            valueIsReadable: false
        ))
    }

    @Test func failedControlValueReadIsRecordedAsUnsupportedNotReadbackCapable() throws {
        let fixture = makeControlsFixture(unreadableControlValueIndexes: [1])
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        let predelay = try #require(result.manifest.parameters.first { $0.name == "Predelay" })
        let isUnsupported = predelay.valueKind == .unsupported
        #expect(isUnsupported)
        let hasUnreadableValue = result.rowObservations[1].classification == .parameter(
            controlRole: .slider,
            valueIsReadable: false
        )
        #expect(hasUnreadableValue)
    }

    @Test func producedManifestIsUnapprovedAndPerformsNoAXWrite() throws {
        let fixture = makeControlsFixture()
        let manifest = try #require(ControlsViewParameterEnumerator.manifest(
            from: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        let isApproved = manifest.approved
        let performedNoWrites = fixture.builder.setCalls.isEmpty && fixture.builder.actionCalls.isEmpty
        #expect(!isApproved)
        #expect(performedNoWrites)
    }

    @Test func everyProducedParameterIsPresentBeforeRejectingExactWriteReadback() throws {
        let fixture = makeControlsFixture()
        let manifest = try #require(ControlsViewParameterEnumerator.manifest(
            from: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))
        let hasProducedParameters = !manifest.parameters.isEmpty
        #expect(hasProducedParameters)

        let claimsExactWriteReadback = manifest.parameters.contains {
            $0.valueKind == .exactWriteReadback
        }
        #expect(!claimsExactWriteReadback)
    }

    @Test func controlRolesChangeTheUISignatureFingerprintWithoutChangingRefusalState() throws {
        let originalFixture = makeControlsFixture()
        var changedRows = measuredRows
        // A placeholder row remains refused for the same reason while its
        // observed (but unaddressable) control role changes.
        changedRows[2].controlRole = .checkBox
        let changedFixture = makeControlsFixture(rows: changedRows)

        let original = try #require(ControlsViewParameterEnumerator.enumerate(
            in: originalFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: originalFixture.runtime
        ))
        let changed = try #require(ControlsViewParameterEnumerator.enumerate(
            in: changedFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: changedFixture.runtime
        ))

        let signatureChanged = original.manifest.uiSignatureFingerprint
            != changed.manifest.uiSignatureFingerprint
        #expect(signatureChanged)
        let refusalStateStayedTheSame = original.rowObservations[2].classification
            == changed.rowObservations[2].classification
        #expect(refusalStateStayedTheSame)
    }

    @Test func refusalStateChangesTheUISignatureFingerprintWithoutChangingControlRoles() throws {
        let originalFixture = makeControlsFixture()
        let changedFixture = makeControlsFixture(
            cellBinding: .separateLabelAndControl(rowIndex: 7)
        )

        let original = try #require(ControlsViewParameterEnumerator.enumerate(
            in: originalFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: originalFixture.runtime
        ))
        let changed = try #require(ControlsViewParameterEnumerator.enumerate(
            in: changedFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: changedFixture.runtime
        ))

        let signatureChanged = original.manifest.uiSignatureFingerprint
            != changed.manifest.uiSignatureFingerprint
        #expect(signatureChanged)
        let controlRolesStayedTheSame = original.rowObservations[7].controlRoles
            == changed.rowObservations[7].controlRoles
        #expect(controlRolesStayedTheSame)
        let refusalStateChanged = original.rowObservations[7].classification
            != changed.rowObservations[7].classification
        #expect(refusalStateChanged)
    }

    @Test func unreadableRowLabelRefusesInsteadOfHashingAnUnstableNilLabel() {
        let fixture = makeControlsFixture(unreadableLabelIndexes: [7])
        let result = ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )

        let refusedUnstableLabel = result == nil
        #expect(refusedUnstableLabel)
    }

    @Test func unreadableControlRoleRefusesInsteadOfSilentlyDroppingTheControl() {
        var rows = measuredRows
        rows[7].additionalControlRole = .checkBox
        let fixture = makeControlsFixture(
            rows: rows,
            unreadableAdditionalControlRoleIndexes: [7]
        )

        let result = ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )

        let refusedIncompleteControlScan = result == nil
        #expect(refusedIncompleteControlScan)
    }

    @Test func aSupportedControlInAnotherCellRefusesTheOtherwisePairedRowAsAmbiguous() throws {
        var rows = measuredRows
        rows[7].additionalControlRole = .checkBox
        let fixture = makeControlsFixture(
            rows: rows,
            cellBinding: .pairedPrimaryAndSeparateAdditional(rowIndex: 7)
        )
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        #expect(result.rowObservations[7].controlRoles == ["AXCheckBox", "AXSlider"])
        #expect(result.rowObservations[7].classification == .refusedAmbiguousControl(
            roles: ["AXCheckBox", "AXSlider"]
        ))
        #expect(!result.manifest.parameters.contains { $0.name == "Mix" })
    }

    @Test func unreadableCellDescendantsRefuseInsteadOfClassifyingAPartialCell() {
        let fixture = makeControlsFixture(unreadableCellChildIndexes: [7])
        let result = ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )

        let refusedIncompleteCellScan = result == nil
        #expect(refusedIncompleteCellScan)
    }

    @Test func tableBindingRequiresWindowRowsCellsAndSharedCellPairing() throws {
        let nonWindowFixture = makeControlsFixture()
        nonWindowFixture.builder.setRole(nonWindowFixture.window, kAXGroupRole as String)
        let nonWindowResult = ControlsViewParameterEnumerator.enumerate(
            in: nonWindowFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: nonWindowFixture.runtime
        )
        let refusedNonWindowRoot = nonWindowResult == nil
        #expect(refusedNonWindowRoot)

        let fallbackFixture = makeControlsFixture(
            exposesRowsAttribute: false,
            includesNonRowTableChild: true
        )
        let fallbackResult = ControlsViewParameterEnumerator.enumerate(
            in: fallbackFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fallbackFixture.runtime
        )
        let refusedNonRowFallback = fallbackResult == nil
        #expect(refusedNonRowFallback)

        let celllessFixture = makeControlsFixture(cellBinding: .absent)
        let celllessResult = ControlsViewParameterEnumerator.enumerate(
            in: celllessFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: celllessFixture.runtime
        )
        let refusedCelllessTable = celllessResult == nil
        #expect(refusedCelllessTable)

        let unpairedFixture = makeControlsFixture(
            cellBinding: .separateLabelAndControl(rowIndex: 7)
        )
        let unpairedResult = try #require(ControlsViewParameterEnumerator.enumerate(
            in: unpairedFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: unpairedFixture.runtime
        ))
        #expect(unpairedResult.rowObservations[7].classification == .refusedUnpairedLabelAndControl)
        let emittedMix = unpairedResult.manifest.parameters.contains { $0.name == "Mix" }
        #expect(!emittedMix)
    }

    @Test func labelledSectionRowsAreRetainedWithoutWeakeningTableBinding() throws {
        var rows = measuredRows
        rows.insert(RowFixture(
            label: "Dynamics",
            controlRole: .slider,
            value: nil,
            valueDescription: nil,
            valueSettable: false,
            additionalControlRole: nil,
            includesControl: false
        ), at: 0)
        let fixture = makeControlsFixture(rows: rows)
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        #expect(result.rowObservations[0].observedLabel == "Dynamics")
        #expect(result.rowObservations[0].classification == .refusedNoControl)

        var labelsOnly = rows
        for index in labelsOnly.indices {
            labelsOnly[index].includesControl = false
        }
        let labelsOnlyFixture = makeControlsFixture(rows: labelsOnly)
        #expect(ControlsViewParameterEnumerator.enumerate(
            in: labelsOnlyFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: labelsOnlyFixture.runtime
        ) == nil)
    }

    @Test func missingOrUnreadableWindowTitleCannotAdmitTheTrackAsPluginName() {
        let emptyTitleFixture = makeControlsFixture(
            windowTitle: "",
            pluginTextPlacement: .nested
        )
        let emptyTitleResult = ControlsViewParameterEnumerator.enumerate(
            in: emptyTitleFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: emptyTitleFixture.runtime
        )
        let refusedEmptyTitle = emptyTitleResult == nil
        #expect(refusedEmptyTitle)

        let unreadableTitleFixture = makeControlsFixture(
            pluginTextPlacement: .nested,
            unreadableWindowTitle: true
        )
        let unreadableTitleResult = ControlsViewParameterEnumerator.enumerate(
            in: unreadableTitleFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: unreadableTitleFixture.runtime
        )
        let refusedUnreadableTitle = unreadableTitleResult == nil
        #expect(refusedUnreadableTitle)
    }

    @Test func pluginNameUsesDirectHeaderTextAndExcludesTheMeasuredTrackTitle() throws {
        let normalFixture = makeControlsFixture(pluginName: "Raum", trackName: "Compressor")
        let normal = try #require(ControlsViewParameterEnumerator.enumerate(
            in: normalFixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: normalFixture.runtime
        ))

        #expect(normal.manifest.pluginName == "Raum")
        #expect(normal.identityEvidence.windowTitle == "Compressor")
        #expect(normal.identityEvidence.directStaticTextValues == ["Raum", "Compressor"])
        #expect(normal.identityEvidence.canonicalPluginIdentifier == nil)
    }

    @Test func unsupportedOptionalWindowIdentifierIsDefinitiveAbsence() throws {
        let fixture = makeControlsFixture(windowIdentifierReadError: .attributeUnsupported)
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        #expect(result.identityEvidence.observedWindowAXIdentifier == nil)
        #expect(!result.manifest.parameters.isEmpty)
    }

    @Test func noValueOptionalWindowIdentifierIsDefinitiveAbsence() throws {
        let fixture = makeControlsFixture(windowIdentifierReadError: .noValue)
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        ))

        #expect(result.identityEvidence.observedWindowAXIdentifier == nil)
        #expect(!result.manifest.parameters.isEmpty)
    }

    @Test func failedOptionalWindowIdentifierReadStillRefusesIdentity() {
        let fixture = makeControlsFixture(windowIdentifierReadError: .failure)
        let result = ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )

        #expect(result == nil)
    }

    @Test func unreadableDirectHeaderRoleRefusesIdentityInsteadOfIgnoringTheCandidate() {
        let fixture = makeControlsFixture(unreadableDirectHeaderRole: true)
        let result = ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )

        let refusedIncompleteHeaderScan = result == nil
        #expect(refusedIncompleteHeaderScan)
    }

    @Test func exactPluginAndTrackNameCollisionRefusesIdentity() {
        let fixture = makeControlsFixture(pluginName: "Raum", trackName: "Raum")
        let result = ControlsViewParameterEnumerator.enumerate(
            in: fixture.window,
            buildFingerprint: "Logic-12.x",
            runtime: fixture.runtime
        )

        let refusedAmbiguousIdentity = result == nil
        #expect(refusedAmbiguousIdentity)
    }
}

private struct ControlsFixture {
    let builder: FakeAXRuntimeBuilder
    let window: AXUIElement
    let runtime: AXHelpers.Runtime
    let depthBoundaryReadFailure: DepthBoundaryReadFailure?
    let rowListReadCounter: LockedRowListReadCounter?
    let rowStructureReadCounter: LockedRowStructureReadCounter?
    let cellContentReadCounter: LockedRowStructureReadCounter?
    let cellAssociationReadCounters: [LockedRowStructureReadCounter]
}

private struct RowFixture {
    var label: String
    var controlRole: GenericParameterControlRole
    /// The fixture needs a readable AXValue for the enum's readback claim.
    /// The supplied re-measurement gives the user-facing strings below; it
    /// does not establish a normalized/raw conversion, so these are only
    /// non-empty AX-value witnesses and are never asserted as raw units.
    var value: String?
    var valueDescription: String?
    var valueSettable: Bool
    var additionalControlRole: GenericParameterControlRole?
    var includesControl: Bool = true
}

// The supplied re-measurement names 18 physical rows. Its aggregate says 14
// AXSlider rows, while the itemized labels include thirteen named sliders and
// two '-' slider rows (15); the fixture keeps every itemized row rather than
// silently deleting a measured label to make that aggregate add up.
private let measuredRows: [RowFixture] = [
    RowFixture(label: "Sync:", controlRole: .checkBox, value: "0", valueDescription: "", valueSettable: false, additionalControlRole: nil),
    RowFixture(label: "Predelay:", controlRole: .slider, value: "0.00 ms", valueDescription: "0.00 ms", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "-", controlRole: .slider, value: "-", valueDescription: "-", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "-", controlRole: .slider, value: "-", valueDescription: "-", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Feedback:", controlRole: .slider, value: "0.0 %", valueDescription: "0.0 %", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Low Cut:", controlRole: .slider, value: "Off", valueDescription: "Off", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "High Cut:", controlRole: .slider, value: "Off", valueDescription: "Off", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Mix:", controlRole: .slider, value: "50.0 %", valueDescription: "50.0 %", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "MixLock:", controlRole: .checkBox, value: "0", valueDescription: "", valueSettable: false, additionalControlRole: nil),
    RowFixture(label: "Mode:", controlRole: .slider, value: "Airy", valueDescription: "Airy", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Diffusion:", controlRole: .slider, value: "25.0 %", valueDescription: "25.0 %", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Size:", controlRole: .slider, value: "50.0 %", valueDescription: "50.0 %", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Decay:", controlRole: .slider, value: "4.8 s", valueDescription: "4.8 s", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Density:", controlRole: .slider, value: "Dense", valueDescription: "Dense", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Modulation:", controlRole: .slider, value: "25.0 %", valueDescription: "25.0 %", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Damp:", controlRole: .slider, value: "25.0 %", valueDescription: "25.0 %", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Reverb:", controlRole: .slider, value: "100.0 %", valueDescription: "100.0 %", valueSettable: true, additionalControlRole: nil),
    RowFixture(label: "Freeze:", controlRole: .popUpButton, value: "0", valueDescription: "", valueSettable: false, additionalControlRole: nil),
]

private enum CellBinding {
    case paired
    case absent
    case separateLabelAndControl(rowIndex: Int)
    case pairedPrimaryAndSeparateAdditional(rowIndex: Int)
}

private enum PluginTextPlacement {
    case direct
    case nested
}

private enum DepthBoundaryChildrenFixture {
    case empty
    case nonempty
    case readError(AXError)
    case boundaryReadError(AXError)
}

private enum RowListMutation: Sendable {
    case dropLast
    case replace(index: Int)
    case swap(Int, Int)
}

private enum RowStructureMutation: Sendable {
    case replaceCell(rowIndex: Int)
}

private enum CellContentMutation: Sendable {
    case replaceLabel(rowIndex: Int)
    case replaceControl(rowIndex: Int)
    case pairSeparatedEndpoints(rowIndex: Int)
}

private final class LockedDepthBoundaryReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedRowListReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedRowStructureReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private struct DepthBoundaryReadFailure: @unchecked Sendable {
    let elementID: Int
    let error: AXError
    let failOnRead: Int?
    let reads = LockedDepthBoundaryReadCounter()

    var readCount: Int { reads.current }

    func shouldFailThisRead() -> Bool {
        let read = reads.next()
        return failOnRead == nil || failOnRead == read
    }
}

private func makeControlsFixture(
    pluginName: String = "Raum",
    trackName: String = "Audio 1",
    windowTitle: String? = nil,
    rows: [RowFixture] = measuredRows,
    exposesRowsAttribute: Bool = true,
    includesNonRowTableChild: Bool = false,
    duplicateRowIndex: Int? = nil,
    duplicateCellSourceIndex: Int? = nil,
    duplicateLabelSourceIndex: Int? = nil,
    duplicateControlSourceIndex: Int? = nil,
    cellBinding: CellBinding = .paired,
    pluginTextPlacement: PluginTextPlacement = .direct,
    unreadableLabelIndexes: Set<Int> = [],
    unreadableWindowTitle: Bool = false,
    unreadableControlValueIndexes: Set<Int> = [],
    unreadableAdditionalControlRoleIndexes: Set<Int> = [],
    unreadableCellChildIndexes: Set<Int> = [],
    emptyCellIndexes: Set<Int> = [],
    depthBoundaryIndex: Int? = nil,
    depthBoundaryChildren: DepthBoundaryChildrenFixture = .nonempty,
    leafChildrenReadError: AXError? = nil,
    unreadableDirectHeaderRole: Bool = false,
    windowIdentifierReadError: AXError? = nil,
    rowListMutation: RowListMutation? = nil,
    rowStructureMutation: RowStructureMutation? = nil,
    cellContentMutation: CellContentMutation? = nil
) -> ControlsFixture {
    let builder = FakeAXRuntimeBuilder()
    let window = builder.element(90_000)
    let table = builder.element(90_001)
    builder.setRole(window, kAXWindowRole as String)
    builder.setAttribute(window, kAXTitleAttribute as String, windowTitle ?? trackName)
    builder.setRole(table, kAXTableRole as String)

    var labelElementIDs: [Int] = []
    var controlElementIDs: [Int] = []
    var additionalControlElementIDs: [Int: Int] = [:]
    var unreadableCellChildElementIDs: [Int] = []
    var depthBoundaryReadFailure: DepthBoundaryReadFailure?
    var primaryControlElements: [AXUIElement] = []
    var primaryLabelElements: [AXUIElement] = []
    var primaryCellElements: [AXUIElement] = []
    let rowElements = rows.enumerated().map { rowIndex, rowFixture -> AXUIElement in
        let base = 90_100 + rowIndex * 20
        let row = builder.element(base)
        let label: AXUIElement
        if let duplicateLabelSourceIndex,
           rowIndex == duplicateLabelSourceIndex + 1,
           primaryLabelElements.indices.contains(duplicateLabelSourceIndex) {
            label = primaryLabelElements[duplicateLabelSourceIndex]
        } else {
            label = builder.element(base + 1)
        }
        let control: AXUIElement
        if let duplicateControlSourceIndex,
           rowIndex == duplicateControlSourceIndex + 1,
           primaryControlElements.indices.contains(duplicateControlSourceIndex) {
            control = primaryControlElements[duplicateControlSourceIndex]
        } else {
            control = builder.element(base + 2)
            configure(
                control,
                fixture: rowFixture,
                role: rowFixture.controlRole,
                builder: builder
            )
        }
        primaryControlElements.append(control)
        primaryLabelElements.append(label)
        labelElementIDs.append(builder.elementID(label))
        controlElementIDs.append(builder.elementID(control))
        builder.setRole(row, kAXRowRole as String)
        builder.setRole(label, kAXStaticTextRole as String)
        builder.setAttribute(label, kAXValueAttribute as String, rowFixture.label)

        var controls = rowFixture.includesControl ? [control] : []
        if let additionalControlRole = rowFixture.additionalControlRole {
            let additionalControl = builder.element(base + 3)
            configure(
                additionalControl,
                fixture: rowFixture,
                role: additionalControlRole,
                builder: builder
            )
            controls.append(additionalControl)
            additionalControlElementIDs[rowIndex] = builder.elementID(additionalControl)
        }

        switch cellBinding {
        case .paired:
            let cell: AXUIElement
            if let duplicateCellSourceIndex,
               rowIndex == duplicateCellSourceIndex + 1,
               primaryCellElements.indices.contains(duplicateCellSourceIndex) {
                cell = primaryCellElements[duplicateCellSourceIndex]
            } else {
                cell = builder.element(base + 4)
            }
            builder.setRole(cell, kAXCellRole as String)
            var cellChildren = [label] + controls
            if depthBoundaryIndex == rowIndex {
                let groups = (0..<4).map { builder.element(base + 7 + $0) }
                let hiddenControl = builder.element(base + 11)
                groups.forEach { builder.setRole($0, kAXGroupRole as String) }
                builder.setRole(hiddenControl, GenericParameterControlRole.slider.rawValue)
                builder.setChildren(groups[0], [groups[1]])
                switch depthBoundaryChildren {
                case .empty:
                    builder.setChildren(groups[1], [])
                case .nonempty:
                    builder.setChildren(groups[1], [groups[2]])
                    builder.setChildren(groups[2], [groups[3]])
                    builder.setChildren(groups[3], [hiddenControl])
                case .readError(let error):
                    builder.setChildren(groups[1], [])
                    depthBoundaryReadFailure = DepthBoundaryReadFailure(
                        elementID: builder.elementID(groups[1]),
                        error: error,
                        failOnRead: nil
                    )
                case .boundaryReadError(let error):
                    builder.setChildren(groups[1], [])
                    depthBoundaryReadFailure = DepthBoundaryReadFailure(
                        elementID: builder.elementID(groups[1]),
                        error: error,
                        failOnRead: 2
                    )
                }
                cellChildren.append(groups[0])
            }
            if unreadableCellChildIndexes.contains(rowIndex) {
                let unreadableDescendant = builder.element(base + 6)
                builder.setRole(unreadableDescendant, kAXGroupRole as String)
                cellChildren.append(unreadableDescendant)
                unreadableCellChildElementIDs.append(builder.elementID(unreadableDescendant))
            }
            builder.setChildren(cell, emptyCellIndexes.contains(rowIndex) ? [] : cellChildren)
            builder.setChildren(row, [cell])
            primaryCellElements.append(cell)
        case .absent:
            builder.setChildren(row, [label] + controls)
        case .separateLabelAndControl(let targetIndex) where targetIndex == rowIndex:
            let labelCell = builder.element(base + 4)
            let controlCell = builder.element(base + 5)
            builder.setRole(labelCell, kAXCellRole as String)
            builder.setRole(controlCell, kAXCellRole as String)
            builder.setChildren(labelCell, [label])
            builder.setChildren(controlCell, controls)
            builder.setChildren(row, [labelCell, controlCell])
        case .pairedPrimaryAndSeparateAdditional(let targetIndex) where targetIndex == rowIndex:
            let primaryCell = builder.element(base + 4)
            let additionalCell = builder.element(base + 5)
            builder.setRole(primaryCell, kAXCellRole as String)
            builder.setRole(additionalCell, kAXCellRole as String)
            builder.setChildren(primaryCell, [label] + Array(controls.prefix(1)))
            builder.setChildren(additionalCell, Array(controls.dropFirst()))
            builder.setChildren(row, [primaryCell, additionalCell])
        case .separateLabelAndControl, .pairedPrimaryAndSeparateAdditional:
            let cell = builder.element(base + 4)
            builder.setRole(cell, kAXCellRole as String)
            builder.setChildren(cell, [label] + controls)
            builder.setChildren(row, [cell])
        }
        return row
    }
    var tableChildren = rowElements
    if let duplicateRowIndex, rowElements.indices.contains(duplicateRowIndex) {
        tableChildren.insert(rowElements[duplicateRowIndex], at: duplicateRowIndex + 1)
    }
    if includesNonRowTableChild {
        let unrelatedChild = builder.element(91_000)
        builder.setRole(unrelatedChild, kAXGroupRole as String)
        tableChildren.append(unrelatedChild)
    }
    builder.setChildren(table, tableChildren)
    if exposesRowsAttribute {
        builder.setAttribute(table, kAXRowsAttribute as String, tableChildren)
    }

    let pluginText = builder.element(90_010)
    let trackText = builder.element(90_011)
    let headerDecoration = builder.element(90_013)
    builder.setRole(pluginText, kAXStaticTextRole as String)
    builder.setAttribute(pluginText, kAXValueAttribute as String, pluginName)
    builder.setRole(trackText, kAXStaticTextRole as String)
    builder.setAttribute(trackText, kAXValueAttribute as String, trackName)
    builder.setRole(headerDecoration, kAXGroupRole as String)
    switch pluginTextPlacement {
    case .direct:
        builder.setChildren(window, [pluginText, trackText, headerDecoration, table])
    case .nested:
        let pluginContainer = builder.element(90_012)
        builder.setRole(pluginContainer, kAXGroupRole as String)
        builder.setChildren(pluginContainer, [pluginText])
        builder.setChildren(window, [pluginContainer, trackText, headerDecoration, table])
    }

    let unreadableLabelElementIDs = Set(unreadableLabelIndexes.compactMap { index in
        labelElementIDs.indices.contains(index) ? labelElementIDs[index] : nil
    })
    let unreadableControlValueElementIDs = Set(unreadableControlValueIndexes.compactMap { index in
        controlElementIDs.indices.contains(index) ? controlElementIDs[index] : nil
    })
    let unreadableAdditionalControlRoleElementIDs = Set(
        unreadableAdditionalControlRoleIndexes.compactMap { additionalControlElementIDs[$0] }
    )
    let unreadableCellElementIDs = Set(unreadableCellChildElementIDs)
    let leafElementIDs = Set(
        labelElementIDs
            + controlElementIDs
            + Array(additionalControlElementIDs.values)
            + [
                builder.elementID(pluginText),
                builder.elementID(trackText),
                builder.elementID(headerDecoration),
            ]
    )
    let windowID = builder.elementID(window)
    let tableID = builder.elementID(table)
    let headerDecorationID = builder.elementID(headerDecoration)
    let depthBoundaryFailure = depthBoundaryReadFailure
    let observedTableChildren = tableChildren
    let replacementRow = builder.element(92_000)
    builder.setRole(replacementRow, kAXRowRole as String)
    let rowListReadCounter = rowListMutation == nil ? nil : LockedRowListReadCounter()
    let rowStructureMutationData: (rowID: Int, replacementCell: AXUIElement)?
    switch rowStructureMutation {
    case .replaceCell(let rowIndex)
        where rowElements.indices.contains(rowIndex)
            && primaryLabelElements.indices.contains(rowIndex)
            && primaryControlElements.indices.contains(rowIndex):
        let replacementCell = builder.element(93_000)
        builder.setRole(replacementCell, kAXCellRole as String)
        builder.setChildren(replacementCell, [
            primaryLabelElements[rowIndex],
            primaryControlElements[rowIndex],
        ])
        rowStructureMutationData = (
            rowID: builder.elementID(rowElements[rowIndex]),
            replacementCell: replacementCell
        )
    case .replaceCell, nil:
        rowStructureMutationData = nil
    }
    let rowStructureReadCounter = rowStructureMutationData == nil
        ? nil
        : LockedRowStructureReadCounter()
    let cellContentMutationData: (cellID: Int, children: [AXUIElement])?
    switch cellContentMutation {
    case .replaceLabel(let rowIndex)
        where primaryCellElements.indices.contains(rowIndex)
            && primaryControlElements.indices.contains(rowIndex)
            && rows.indices.contains(rowIndex):
        let replacementLabel = builder.element(94_000)
        builder.setRole(replacementLabel, kAXStaticTextRole as String)
        builder.setAttribute(
            replacementLabel,
            kAXValueAttribute as String,
            rows[rowIndex].label
        )
        cellContentMutationData = (
            cellID: builder.elementID(primaryCellElements[rowIndex]),
            children: [replacementLabel, primaryControlElements[rowIndex]]
        )
    case .replaceControl(let rowIndex)
        where primaryCellElements.indices.contains(rowIndex)
            && primaryLabelElements.indices.contains(rowIndex)
            && rows.indices.contains(rowIndex):
        let replacementControl = builder.element(94_001)
        configure(
            replacementControl,
            fixture: rows[rowIndex],
            role: rows[rowIndex].controlRole,
            builder: builder
        )
        cellContentMutationData = (
            cellID: builder.elementID(primaryCellElements[rowIndex]),
            children: [primaryLabelElements[rowIndex], replacementControl]
        )
    case .replaceLabel, .replaceControl, .pairSeparatedEndpoints, nil:
        cellContentMutationData = nil
    }
    let cellContentReadCounter = cellContentMutationData == nil
        ? nil
        : LockedRowStructureReadCounter()
    let cellAssociationMutationData: [(
        cellID: Int,
        children: [AXUIElement],
        counter: LockedRowStructureReadCounter
    )]
    switch cellContentMutation {
    case .pairSeparatedEndpoints(let rowIndex)
        where primaryLabelElements.indices.contains(rowIndex)
            && primaryControlElements.indices.contains(rowIndex):
        let base = 90_100 + rowIndex * 20
        cellAssociationMutationData = [
            (
                cellID: builder.elementID(builder.element(base + 4)),
                children: [
                    primaryLabelElements[rowIndex],
                    primaryControlElements[rowIndex],
                ],
                counter: LockedRowStructureReadCounter()
            ),
            (
                cellID: builder.elementID(builder.element(base + 5)),
                children: [],
                counter: LockedRowStructureReadCounter()
            ),
        ]
    case .pairSeparatedEndpoints, .replaceLabel, .replaceControl, nil:
        cellAssociationMutationData = []
    }
    let runtime: AXHelpers.Runtime
    if !unreadableLabelElementIDs.isEmpty
        || unreadableWindowTitle
        || !unreadableControlValueElementIDs.isEmpty
        || !unreadableAdditionalControlRoleElementIDs.isEmpty
        || !unreadableCellElementIDs.isEmpty
        || depthBoundaryFailure != nil
        || leafChildrenReadError != nil
        || unreadableDirectHeaderRole
        || windowIdentifierReadError != nil
        || rowListMutation != nil
        || rowStructureMutationData != nil
        || cellContentMutationData != nil
        || !cellAssociationMutationData.isEmpty {
        runtime = builder.makeAXRuntime(
            attributeValueResultHandler: { element, attribute in
                let elementID = builder.elementID(element)
                if attribute == (kAXRowsAttribute as String), elementID == tableID,
                   let rowListReadCounter {
                    let read = rowListReadCounter.next()
                    var observedRows = observedTableChildren
                    if read > 1, let rowListMutation {
                        switch rowListMutation {
                        case .dropLast:
                            observedRows.removeLast()
                        case .replace(let index):
                            observedRows[index] = replacementRow
                        case .swap(let first, let second):
                            observedRows.swapAt(first, second)
                        }
                    }
                    return .success(observedRows as NSArray)
                }
                let unreadableLabel = attribute == (kAXValueAttribute as String)
                    && unreadableLabelElementIDs.contains(elementID)
                let unreadableTitle = unreadableWindowTitle
                    && attribute == (kAXTitleAttribute as String)
                    && elementID == windowID
                let unreadableControlValue = unreadableControlValueElementIDs.contains(elementID)
                    && (attribute == (kAXValueAttribute as String)
                        || attribute == (kAXValueDescriptionAttribute as String))
                let unreadableAdditionalControlRole = attribute == (kAXRoleAttribute as String)
                    && unreadableAdditionalControlRoleElementIDs.contains(elementID)
                let unreadableHeaderRole = unreadableDirectHeaderRole
                    && attribute == (kAXRoleAttribute as String)
                    && elementID == headerDecorationID
                if attribute == (kAXIdentifierAttribute as String), elementID == windowID,
                   let windowIdentifierReadError {
                    return .failure(AXHelpers.AXStatusError(raw: windowIdentifierReadError.rawValue))
                }
                guard unreadableLabel
                    || unreadableTitle
                    || unreadableControlValue
                    || unreadableAdditionalControlRole
                    || unreadableHeaderRole else {
                    return nil
                }
                return .failure(AXHelpers.AXStatusError(raw: AXError.failure.rawValue))
            },
            childrenResultHandler: { element in
                let elementID = builder.elementID(element)
                if let mutation = cellAssociationMutationData.first(where: {
                    $0.cellID == elementID
                }) {
                    let read = mutation.counter.next()
                    if read >= 7 {
                        return .success(mutation.children)
                    }
                }
                if let cellContentMutationData, let cellContentReadCounter,
                   elementID == cellContentMutationData.cellID {
                    let read = cellContentReadCounter.next()
                    if read >= 6 {
                        return .success(cellContentMutationData.children)
                    }
                }
                if let rowStructureMutationData, let rowStructureReadCounter,
                   elementID == rowStructureMutationData.rowID {
                    let read = rowStructureReadCounter.next()
                    if read >= 4 {
                        return .success([rowStructureMutationData.replacementCell])
                    }
                }
                if let depthBoundaryFailure,
                   elementID == depthBoundaryFailure.elementID,
                   depthBoundaryFailure.shouldFailThisRead() {
                    return .failure(AXHelpers.AXStatusError(
                        raw: depthBoundaryFailure.error.rawValue
                    ))
                }
                if unreadableCellElementIDs.contains(elementID) {
                    return .failure(AXHelpers.AXStatusError(raw: AXError.failure.rawValue))
                }
                if leafElementIDs.contains(elementID), let leafChildrenReadError {
                    return .failure(AXHelpers.AXStatusError(raw: leafChildrenReadError.rawValue))
                }
                return nil
            },
            setAttributeHandler: nil,
            performActionHandler: nil
        )
    } else {
        runtime = builder.makeAXRuntime()
    }
    return ControlsFixture(
        builder: builder,
        window: window,
        runtime: runtime,
        depthBoundaryReadFailure: depthBoundaryFailure,
        rowListReadCounter: rowListReadCounter,
        rowStructureReadCounter: rowStructureReadCounter,
        cellContentReadCounter: cellContentReadCounter,
        cellAssociationReadCounters: cellAssociationMutationData.map(\.counter)
    )
}

private func configure(
    _ control: AXUIElement,
    fixture: RowFixture,
    role: GenericParameterControlRole,
    builder: FakeAXRuntimeBuilder
) {
    builder.setRole(control, role.rawValue)
    if let value = fixture.value {
        builder.setAttribute(control, kAXValueAttribute as String, value)
    }
    if let valueDescription = fixture.valueDescription {
        builder.setAttribute(control, kAXValueDescriptionAttribute as String, valueDescription)
    }
    builder.setAttributeSettable(
        control,
        kAXValueAttribute as String,
        fixture.valueSettable
    )
}

private func trimmed(_ value: String) -> String? {
    let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return result.isEmpty ? nil : result
}

@Suite("Measured Controls parameters")
struct MeasuredControlTests {
    @Test func onlyMeasuredStepsAndUnits() throws {
        let vinyl = try #require(MeasuredControl.lookup("Vinyl"))
        let trash = try #require(MeasuredControl.lookup("Trash"))
        #expect(MeasuredControl.table.map(\.name) == ["Mix", "Input Gain", "Global Mix"])
        #expect(vinyl.raw(-30) == 0 && vinyl.raw(20) == 500)
        #expect(vinyl.raw(-30.1) == nil && vinyl.raw(20.1) == nil)
        #expect(trash.raw(0) == 0 && trash.raw(100) == 100)
        #expect(trash.raw(-1) == nil && trash.raw(101) == nil)
        #expect(vinyl.neighbours(-0.05) == [-0.1, 0])
        #expect(trash.neighbours(25.5) == [25, 26])
        #expect(MeasuredControl.raum.neighbours(65) == [50, 80])
        for control in [vinyl, trash] {
            for position in 0...control.maximum {
                #expect(control.raw(control.value(position)) == position)
            }
            let result = control.invalidValue("set_param_verified", 7.55)
            let object = try JSONSerialization.jsonObject(with: Data(result.message.utf8))
            let body = try #require(object as? [String: Any])
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(!attempted)
            #expect(body["neighbouring_values"] as? [Double] == control.neighbours(7.55))
        }
    }

    @Test func pageBuildAndRegisteredVersionMustAgree() throws {
        for (plugin, version, signature) in [
            ("Vinyl", "1.13.0.605", "559e160bbefd326ba3ee436b927944e022b97867e7ec17bc9c09f7d87cc46650"),
            ("Trash", "1.3.0.1012", "d54d6c9f045991035758c54e487ff3f5f8bb91dac62c33e6b085052eadeaed26"),
        ] {
            let control = try #require(MeasuredControl.lookup(plugin))
            func page(_ image: String, _ layout: String) -> PluginCapabilityManifest {
                .init(provider: .controlsViewAX, pluginName: plugin, buildFingerprint: image,
                      uiSignatureFingerprint: layout, parameters: [], approved: false, manifestFingerprint: "")
            }
            #expect(control.matchesPage(page(control.build, signature)))
            #expect(!control.matchesPage(page(control.build, signature + "changed")))
            #expect(!control.matchesPage(page(MeasuredControl.raum.build, signature)))
            let unit: [String: Any] = ["type": "aufx", "manufacturer": "iZtp", "subtype": control.subtype,
                                       "version": Int(control.componentVersion)]
            let info: [String: Any] = ["CFBundleIdentifier": control.bundleID, "CFBundleVersion": version,
                                       "AudioComponents": [unit]]
            #expect(control.matches(info: info, digest: control.build, registeredVersion: control.componentVersion))
            #expect(!control.matches(info: info, digest: "other", registeredVersion: control.componentVersion))
            #expect(!control.matches(info: info, digest: control.build, registeredVersion: control.componentVersion + 1))
        }
    }

    @Test(arguments: ["Vinyl", "Trash"])
    func corroboratedSliderWritesAndRestores(_ plugin: String) throws {
        let control = try #require(MeasuredControl.lookup(plugin))
        let signature = try #require(control.signature)
        var rows = measuredRows
        rows[control.index] = RowFixture(label: control.label, controlRole: .slider, value: nil,
                                         valueDescription: nil, valueSettable: true, additionalControlRole: .slider)
        let f = makeControlsFixture(pluginName: plugin, rows: rows)
        let b = f.builder
        let base = 90100 + 20 * control.index
        let slider = b.element(base + 3)
        b.setRole(b.element(base + 5), "AXValueIndicator")
        b.setChildren(b.element(base + 4), [1, 2, 5, 3].map { b.element(base + $0) })
        b.setAttribute(slider, "AXMinValue", 0)
        b.setAttribute(slider, "AXMaxValue", control.maximum)
        b.setAttribute(slider, "AXEnabled", true)
        func show(_ raw: Int, _ display: String) {
            for id in [2, 3, 5] { b.setAttribute(b.element(base + id), "AXValue", raw) }
            b.setAttribute(b.element(base + 2), "AXValueDescription", display)
        }
        // Supply the recorded page digest separately from the synthetic peer rows.
        func sample() -> MeasuredControl.Sample? {
            guard let read = ControlsViewParameterEnumerator.enumerate(
                in: f.window, buildFingerprint: control.build, runtime: f.runtime) else { return nil }
            let manifest = PluginCapabilityManifest(provider: .controlsViewAX, pluginName: plugin,
                buildFingerprint: control.build, uiSignatureFingerprint: signature,
                parameters: read.manifest.parameters, approved: false, manifestFingerprint: read.manifest.manifestFingerprint)
            return control.sample(.init(manifest: manifest, rowObservations: read.rowObservations,
                                        identityEvidence: read.identityEvidence), window: f.window, runtime: f.runtime)
        }
        let steps: [(Int, Double, String)] = plugin == "Vinyl"
            ? [(300, 0, "+0.00"), (125, -17.5, "-17.5"), (375, 7.5, "+7.50"), (300, 0, "+0.00")]
            : [(100, 100, "100.0"), (25, 25, "25.0"), (75, 75, "75.0"), (100, 100, "100.0")]
        show(steps[0].0, steps[0].2)
        for (position, value, display) in steps.dropFirst() {
            let before = try #require(sample())
            #expect(before.permits(before.parameter))
            let result = control.apply(before, value: value, current: { true }, set: { receiver, raw in
                guard CFEqual(receiver, slider), raw == position else { return false }
                show(raw, display)
                return true
            }, read: sample)
            #expect(result == .verified(attempted: true))
        }
        show(steps[0].0, steps[1].2)
        #expect(sample() == nil)
    }

    @Test func verifiedBatchRetainsTheExactInverse() throws {
        for (plugin, unit, prior, next) in [("Vinyl", "dB", -0.1, 7.5), ("Trash", "%", 29.0, 75.0)] {
            let control = try #require(MeasuredControl.lookup(plugin))
            let ref = control.prefix + "bound"
            let row: [String: Any] = ["param": ref, "unit": unit, "value": next, "expected_before": prior]
            let change = try #require(OSCChannel.measuredChange(row, control: control))
            #expect(change.expected == prior && change.value == next)
            #expect(OSCChannel.measuredChange(row, control: .raum) == nil)
            let invalid = row.merging(["value": 7.55]) { _, new in new }
            #expect(OSCChannel.measuredChange(invalid, control: control) == nil)
            let result = ChannelResult.success(HonestContract.encodeV2StateA(extras: [
                "param": ref, "before": prior, "observed": next, "unit": unit, "write_attempted": true,
                "target_identity": ["insert": 1], "build_fingerprint": control.build,
                "build_evidence": control.mappedBuildEvidence,
            ]))
            let receipt = try #require(OSCChannel.measuredReceipt(result, control: control, ref: ref, value: next))
            #expect(OSCChannel.measuredValue(receipt.item.before, control: control) == prior)
            #expect(OSCChannel.measuredValue(receipt.item.after, control: control) == next)
        }
    }
}

@Suite("Raum 1.3.7 Controls Mix")
struct RaumMixTests {
    private func fixture(rows: [RowFixture] = measuredRows) -> ControlsFixture {
        var rows = rows
        for i in rows.indices where rows[i].controlRole == .slider {
            rows[i].additionalControlRole = .slider
        }
        let f = makeControlsFixture(rows: rows)
        let b = f.builder
        b.setRole(b.element(90245), "AXValueIndicator")
        b.setChildren(b.element(90244), [90241, 90242, 90245, 90243].map { b.element($0) })
        for id in [90242, 90243, 90245] {
            b.setAttribute(b.element(id), "AXValue", 5000)
        }
        b.removeAttribute(b.element(90243), "AXValueDescription")
        b.setAttribute(b.element(90243), "AXMinValue", 0)
        b.setAttribute(b.element(90243), "AXMaxValue", 10000)
        b.setAttribute(b.element(90243), "AXEnabled", true)
        return f
    }

    private func sample(_ f: ControlsFixture, build: String = MeasuredControl.raum.build) -> MeasuredControl.Sample? {
        guard let result = ControlsViewParameterEnumerator.enumerate(
            in: f.window, buildFingerprint: build, runtime: f.runtime
        ) else { return nil }
        return MeasuredControl.raum.sample(result, window: f.window, runtime: f.runtime)
    }

    @Test func missingPeerValuesAreReportedWithoutLosingTheMixBinding() throws {
        let f = fixture()
        let before = try #require(sample(f))
        for id in [90102, 90122] {
            f.builder.removeAttribute(f.builder.element(id), "AXValue")
            f.builder.removeAttribute(f.builder.element(id), "AXValueDescription")
        }
        let partial = try #require(sample(f))
        #expect(partial.parameter == before.parameter)
        #expect(partial.unreadPeerRows == [0, 1])
        let checked = MeasuredControl.raum.apply(before, value: 50, current: { true },
                                    set: { _, _ in nil }, read: { partial })
        #expect(checked == .verified(attempted: false))
        f.builder.removeAttribute(f.builder.element(90243), "AXValue")
        #expect(sample(f) == nil)
    }

    @Test func ordinaryParameterListsStayOnOSC() {
        #expect(!OSCChannel.usesMeasuredControl([["param": "Mix", "value": 80]]))
        #expect(OSCChannel.usesMeasuredControl([["param": "Mix"], ["param": "mix@bound"]]))
    }

    @Test func batchCarriesVerifiedBeforeAndRejectsMissingReadback() throws {
        let ref = "mix@bound"
        let request: [String: Any] = ["param": ref, "unit": "%", "value": 80, "expected_before": 50]
        let change = try #require(OSCChannel.measuredChange(request, control: .raum))
        #expect(change.expected == 50)
        #expect(OSCChannel.measuredChange(request.merging(["value": 65]) { _, new in new }, control: .raum) == nil)
        let result = ChannelResult.success(HonestContract.encodeV2StateA(extras: [
            "param": ref, "before": 50, "observed": 80, "write_attempted": true,
            "unread_peer_rows": [1],
            "target_identity": ["insert": 2], "unit": "%", "build_fingerprint": MeasuredControl.raum.build,
            "build_evidence": MeasuredControl.raum.mappedBuildEvidence,
        ]))
        let receipt = try #require(OSCChannel.measuredReceipt(result, control: .raum, ref: ref, value: 80))
        #expect(receipt.unread == [1])
        #expect(receipt.item.before.holds(0.5, "50.0 %"))
        #expect(receipt.item.after.holds(0.8, "80.0 %"))
        #expect(OSCChannel.measuredReceipt(.error(result.message), control: .raum, ref: ref, value: 80) == nil)
        #expect(OSCChannel.measuredReceipt(result, control: .raum, ref: "other", value: 80) == nil)
    }

    @Test func unrelatedManifestPreservesPendingInverse() throws {
        let b = fixture().builder, binding = MeasuredControl.Binding()
        let first = [b.element(90243)]
        let key = try #require(binding.resolve(nil, owner: 1, signature: "first", elements: first))
        let inverse = try #require(binding.retainForUndo(key))
        defer { withExtendedLifetime(inverse) {} }
        _ = binding.resolve(nil, owner: 2, signature: "other", elements: [b.element(90244)])
        #expect(binding.resolve("rejected", owner: 2, signature: "other", elements: []) == nil)
        #expect(binding.resolve(key, owner: 1, signature: "first", elements: first) == key)
    }

    @Test func sameBuildReplacementInvalidatesReference() throws {
        let b = fixture().builder
        let binding = MeasuredControl.Binding()
        let key = try #require(binding.resolve(nil, owner: 1, signature: "same", elements: [b.element(90243)]))
        #expect(binding.resolve(key, owner: 1, signature: "same", elements: [b.element(90243)]) == key)
        #expect(binding.resolve(key, owner: 1, signature: "same", elements: [b.element(90244)]) == nil)
        #expect(binding.resolve(key, owner: 1, signature: "same", elements: [b.element(90243)]) == nil)
    }

    @Test(arguments: [" :", "\u{A0}:", "\u{FF1A}"])
    func thePageIsKnownByTheColonOfTheLanguageAndNotByAnotherParameter(colon: String) throws {
        var rows = measuredRows.map { row in
            var row = row
            row.label = row.label.replacingOccurrences(of: ":", with: colon)
            return row
        }
        let mix = try #require(sample(fixture(rows: rows)))
        #expect(mix.raw == 5000)
        #expect(mix.permits(mix.parameter))
        rows[10].label = "Volume" + colon
        #expect(sample(fixture(rows: rows)) == nil)
    }

    @Test func aPinnedPageIsComparedInTheCommonFormOfItsLabels() throws {
        let vinyl = try #require(MeasuredControl.lookup("Vinyl"))
        func page(shown: String, common: String?) -> PluginCapabilityManifest {
            .init(provider: .controlsViewAX, pluginName: "Vinyl", buildFingerprint: vinyl.build,
                  uiSignatureFingerprint: shown, parameters: [], approved: false, manifestFingerprint: "m",
                  commonSignatureFingerprint: common)
        }
        let pinned = try #require(vinyl.signature)
        #expect(vinyl.matchesPage(page(shown: pinned, common: pinned)))
        #expect(vinyl.matchesPage(page(shown: "french", common: pinned)))
        #expect(!vinyl.matchesPage(page(shown: pinned, common: "another parameter")))
    }

    @Test func trailingMixLockIsADistinctPinnedLayout() throws {
        let original = try #require(sample(fixture()))
        var rows = measuredRows
        let lock = rows.remove(at: 8)
        rows.append(lock)
        let live = try #require(sample(fixture(rows: rows)))
        #expect(live.raw == 5000)
        #expect(live.parameter != original.parameter)
        #expect(!live.permits(original.parameter))

        var reordered = rows
        reordered.swapAt(15, 16)
        #expect(sample(fixture(rows: reordered)) == nil)
        for index in [8, 16, 17] {
            var wrong = rows
            wrong[index].controlRole = index == 8 ? .checkBox : .slider
            #expect(sample(fixture(rows: wrong)) == nil)
        }
        rows.removeLast()
        #expect(sample(fixture(rows: rows)) == nil)
    }

    @Test func everyCompoundRowNeedsBothSliders() {
        for index in measuredRows.indices where measuredRows[index].controlRole == .slider {
            let f = fixture()
            let base = 90100 + index * 20
            f.builder.setChildren(f.builder.element(base + 4), [f.builder.element(base + 1), f.builder.element(base + 2)])
            #expect(sample(f) == nil)
        }
    }

    @Test func readOnlyMixOutsideWritePair() throws {
        let f = fixture()
        for id in [90242, 90243, 90245] { f.builder.setAttribute(f.builder.element(id), "AXValue", 6500) }
        f.builder.setAttribute(f.builder.element(90242), "AXValueDescription", "65.0 %")
        f.builder.setAttributeSettable(f.builder.element(90243), "AXValue", false)
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: f.window, buildFingerprint: MeasuredControl.raum.build, runtime: f.runtime))
        #expect(MeasuredControl.raum.observedValue(result.rowObservations) == 65)
        #expect(sample(f) == nil)
    }

    @Test func registrationFailuresRemainDistinctAndNeverSupplyAVersion() {
        let failures: [MeasuredControl.Registration] = [.missing, .ambiguous, .unreadable(-50)]
        #expect(failures.allSatisfy({ $0.version == nil }))
        let reasons = failures.compactMap { $0.refusal(for: .raum) }
        #expect(reasons == ["au_registration_missing", "au_registration_ambiguous",
                            "au_version_read_failed_osstatus_-50"])
        #expect(MeasuredControl.Registration.found(66312).refusal(for: .raum) == "au_registered_version_mismatch")
        #expect(MeasuredControl.Registration.found(66311).refusal(for: .raum) == nil)
        #expect(MeasuredControl.Registration.found(66311).version == 66311)
    }

    private static let bundle = "/Library/Audio/Plug-Ins/Components/Raum.component"
    private static let image = MeasuredControl.MappedFile(path: bundle + "/Contents/MacOS/Raum", device: 16777234, inode: 4242)

    private func proof(_ registration: MeasuredControl.Registration, mapped: [MeasuredControl.MappedFile]?,
                       bundles: Int = 1) -> (Result<MeasuredControl.BuildProof, MeasuredControl.Failure>, reads: Int) {
        var reads = 0
        let result = MeasuredControl.raum.buildProof(registration: registration, owner: 77, image: Self.image,
                                        bundlePath: Self.bundle,
                                        mapped: { _ in reads += 1; return mapped }, declaringBundles: { bundles })
        return (result, reads)
    }

    @Test func registryAnswerKeepsTodaysProofAndNeverReadsTheProcess() {
        let found = proof(.found(66311), mapped: nil)
        #expect(found.0 == .success(.registry) && found.reads == 0)
        for (registration, reason) in [(MeasuredControl.Registration.found(66312), "au_registered_version_mismatch"),
                                       (.ambiguous, "au_registration_ambiguous"),
                                       (.unreadable(-50), "au_version_read_failed_osstatus_-50")] {
            let refused = proof(registration, mapped: [Self.image])
            #expect(refused.0 == .failure(.init(reason: reason)) && refused.reads == 0)
        }
    }

    @Test func missingRegistryIsDecidedByTheMappedInstalledFile() {
        let picture = MeasuredControl.MappedFile(path: Self.bundle + "/Contents/Resources/back.png", device: 16777234, inode: 5)
        #expect(proof(.missing, mapped: [Self.image, picture, .init(path: "/usr/lib/libc.dylib", device: 1, inode: 2)]).0
                == .success(.mappedFile))
        #expect(proof(.missing, mapped: [picture]).0
                == .failure(.init(reason: "au_registration_missing_and_mapped_file_nothing_mapped")))
        #expect(MeasuredControl.BuildProof.mappedFile.evidence(for: .raum) == MeasuredControl.raum.mappedBuildEvidence)
    }

    @Test func missingRegistryRefusesNamingBothWhenTheMappedFileDoesNotProve() {
        let prefix = "au_registration_missing_and_mapped_file_"
        let replaced = MeasuredControl.MappedFile(path: Self.image.path, device: Self.image.device, inode: 9)
        let wrongDevice = MeasuredControl.MappedFile(path: Self.image.path, device: 3, inode: Self.image.inode)
        let elsewhere = MeasuredControl.MappedFile(path: Self.bundle + "/Contents/MacOS/Other",
                                           device: Self.image.device, inode: Self.image.inode)
        let outside = MeasuredControl.MappedFile(path: "/Users/x/Raum.component/Contents/MacOS/Raum",
                                         device: Self.image.device, inode: Self.image.inode)
        let cases: [(String, [MeasuredControl.MappedFile]?, Int)] = [
            ("other_inode", [replaced], 1),
            ("other_inode", [wrongDevice], 1),
            ("other_path", [elsewhere], 1),
            ("nothing_mapped", [outside], 1),
            ("nothing_mapped", [], 1),
            ("process_unreadable", nil, 1),
            ("several_files_mapped", [Self.image, replaced], 1),
            ("several_bundles_declare_unit", [Self.image], 2),
        ]
        for (why, mapped, bundles) in cases {
            #expect(proof(.missing, mapped: mapped, bundles: bundles).0 == .failure(.init(reason: prefix + why)))
        }
        #expect(MeasuredControl.Registration.missing.refusal(for: .raum) == "au_registration_missing")
    }

    @Test func unitHostsOfThisLogicCountAndOneUnreadableHostRefuses() {
        let other = MeasuredControl.MappedFile(path: Self.image.path, device: Self.image.device, inode: 9)
        let maps: [pid_t: [MeasuredControl.MappedFile]] = [1: [], 2: [Self.image], 3: [other]]
        func files(_ hosts: [pid_t]?) -> [MeasuredControl.MappedFile]? {
            MeasuredControl.hostedFiles(1, hosts: { _ in hosts }, read: { maps[$0] })
        }
        #expect(proof(.missing, mapped: files([2])).0 == .success(.mappedFile))
        let prefix = "au_registration_missing_and_mapped_file_"
        let refusals: [([pid_t]?, String)] = [([], "nothing_mapped"), ([2, 3], "several_files_mapped"),
                                              ([2, 4], "process_unreadable"), (nil, "process_unreadable")]
        for (hosts, why) in refusals {
            #expect(proof(.missing, mapped: files(hosts)).0 == .failure(.init(reason: prefix + why)))
        }
        #expect(MeasuredControl.isUnitHost("/System/Library/Frameworks/AudioToolbox.framework/XPCServices/AUHostingServiceXPC_arrow.xpc/Contents/MacOS/AUHostingServiceXPC_arrow"))
        #expect(!MeasuredControl.isUnitHost("/Users/x/AUHostingServiceXPC_arrow"))
        #expect(MeasuredControl.liveUnitHosts(getpid()) == [])
    }

    @Test func liveReaderSeesItsOwnExecutableByPathDeviceAndInode() throws {
        let files = try #require(MeasuredControl.liveMappedFiles(getpid()))
        let exe = try #require(Bundle.main.executablePath ?? CommandLine.arguments.first)
        var info = stat()
        #expect(stat(URL(fileURLWithPath: exe).resolvingSymlinksInPath().path, &info) == 0)
        #expect(files.contains { $0.device == UInt32(bitPattern: info.st_dev) && $0.inode == info.st_ino })
        #expect(MeasuredControl.liveMappedFiles(0x7fff_fffe) == nil)
    }

    @Test func buildRequiresExactComponentAndImage() {
        let unit: [String: Any] = ["type": "aufx", "manufacturer": "-NI-", "subtype": "Ni$Q", "version": 66311]
        let info: [String: Any] = ["CFBundleIdentifier": "com.native-instruments.Raum.component",
                                   "CFBundleVersion": "1.3.7", "AudioComponents": [unit]]
        #expect(MeasuredControl.raum.matches(info: info, digest: MeasuredControl.raum.build, registeredVersion: 66311))
        #expect(!MeasuredControl.raum.matches(info: info, digest: "different", registeredVersion: 66311))
        #expect(!MeasuredControl.raum.matches(info: info, digest: MeasuredControl.raum.build, registeredVersion: nil))
        #expect(!MeasuredControl.raum.matches(info: info, digest: MeasuredControl.raum.build, registeredVersion: 66312))
        var changed = info
        changed["CFBundleVersion"] = "1.3.8"
        #expect(!MeasuredControl.raum.matches(info: changed, digest: MeasuredControl.raum.build, registeredVersion: 66311))
        changed = info
        changed["AudioComponents"] = [unit, unit]
        #expect(!MeasuredControl.raum.matches(info: changed, digest: MeasuredControl.raum.build, registeredVersion: 66311))
    }

    @Test func inactiveColonLabelsRemainRefused() throws {
        var rows = measuredRows
        rows[2].label = "-:"
        rows[3].label = "-:"
        rows[3].additionalControlRole = .slider
        let f = fixture(rows: rows)
        let result = try #require(ControlsViewParameterEnumerator.enumerate(
            in: f.window, buildFingerprint: MeasuredControl.raum.build, runtime: f.runtime))
        #expect(result.rowObservations[2].classification == .refusedPlaceholderLabel)
        #expect(result.rowObservations[3].classification == .refusedPlaceholderLabel)
        #expect(result.rowObservations[3].controlRoles == ["AXSlider", "AXSlider"])
        #expect(!result.manifest.parameters.contains(where: { $0.name == "-" }))
    }

    @Test func refusesChangedBuildMissingPageDuplicateAndUnconfirmedRange() throws {
        let f = fixture()
        let original = try #require(sample(f))
        #expect(original.permits(original.parameter))
        #expect(!original.permits(original.parameter + "-stale"))
        #expect(!original.permits(original.parameter.replacingOccurrences(of: MeasuredControl.raum.build, with: "1.3.8")))
        #expect(sample(f, build: "1.3.8") == nil)
        #expect(sample(fixture(rows: Array(measuredRows.dropLast()))) == nil)
        var duplicate = measuredRows
        duplicate[12].label = "Mix:"
        #expect(sample(fixture(rows: duplicate)) == nil)
        f.builder.setAttribute(f.builder.element(90243), "AXMaxValue", 9999)
        #expect(sample(f) == nil)
        #expect(MeasuredControl.raum.raw(50.01) == nil)
        #expect(MeasuredControl.raum.raw(-1) == nil)
    }

    @Test func noWriteOnLateDriftOrUnconfirmedDisplay() throws {
        let f = fixture()
        let before = try #require(sample(f))
        let outcome = MeasuredControl.raum.apply(before, value: 80, current: { true }, set: { _, _ in nil },
                                    read: { Issue.record("no action was attempted"); return nil })
        #expect(outcome == .refused)
        f.builder.setAttribute(f.builder.element(90245), "AXValue", 8000)
        #expect(sample(f) == nil)
        f.builder.setAttribute(f.builder.element(90245), "AXValue", 5000)
        f.builder.setAttribute(f.builder.element(90243), "AXValueDescription", "50.0 %")
        #expect(sample(f) == nil)
    }

    @Test func unchangedMixVerifiesWithoutCallingSetter() throws {
        let f = fixture()
        let before = try #require(sample(f))
        var calls = 0
        let outcome = MeasuredControl.raum.apply(before, value: 50, current: { true }, set: { _, _ in
            calls += 1
            return true
        }, read: { sample(f) })
        #expect(outcome == .verified(attempted: false))
        #expect(calls == 0)
    }

    @Test func repeatRestoreAndNoOpUseOnlyRawSlider() throws {
        let f = fixture()
        var writes = 0
        for target in [80, 80, 50, 80, 50] {
            let before = try #require(sample(f))
            let outcome = MeasuredControl.raum.apply(before, value: Double(target), current: { true }, set: { element, raw in
                writes += 1
                #expect(CFEqual(element, f.builder.element(90243)))
                for id in [90242, 90243, 90245] {
                    f.builder.setAttribute(f.builder.element(id), "AXValue", raw)
                }
                f.builder.setAttribute(f.builder.element(90242), "AXValueDescription", "\(target).0 %")
                return true
            }, read: { sample(f) })
            #expect(outcome == .verified(attempted: before.raw != target * 100))
        }
        #expect(writes == 4)
        #expect(sample(f)?.raw == 5000)
    }

    @Test func staleFeedbackLostReadbackAndCancellationNeverReplay() throws {
        let f = fixture()
        let before = try #require(sample(f))
        for failure in ["timeout", "lost", "stale", "rejected", "unrelated"] {
            var writes = 0
            let result = MeasuredControl.raum.apply(before, value: 80, current: { failure != "timeout" }, set: { _, _ in
                writes += 1
                return failure != "rejected"
            }, read: {
                if failure == "lost" { return nil }
                if failure == "unrelated" {
                    for id in [90242, 90243, 90245] { f.builder.setAttribute(f.builder.element(id), "AXValue", 8000) }
                    f.builder.setAttribute(f.builder.element(90242), "AXValueDescription", "80.0 %")
                    f.builder.setAttribute(f.builder.element(90122), "AXValue", "changed")
                }
                return sample(f)
            })
            #expect(writes == (failure == "timeout" ? 0 : 1))
            #expect(result == (failure == "timeout" ? .refused : .unknown))
        }
    }
}
