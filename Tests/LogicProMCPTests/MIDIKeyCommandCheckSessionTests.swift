@preconcurrency import ApplicationServices
import CoreGraphics
import Testing
@testable import LogicProMCP

@Suite struct MIDIKeyCommandCheckSessionTests {
    private final class Probe: @unchecked Sendable {
        var activated = 0
        var optionKPosts = 0
        var typed: [String] = []
        var postedUnits = 0
        var failedTitles = 0
        var closePresses = 0
        var learnPresses = 0
        var searchWrites = 0
        var ownsGate = true
        var frontmost = true
    }

    private struct Fixture {
        let builder: FakeAXRuntimeBuilder
        let app: AXUIElement
        let window: AXUIElement
        let probe: Probe
        let runtime: MIDIKeyCommandCheckSession.Runtime
    }

    private func fixture(
        windowInitiallyOpen: Bool = false,
        uiLocale: String? = "en-US",
        frontmost: Bool = true,
        loseFocusDuringTyping: Bool = false,
        armedLearn: Bool = false,
        expireOnArm: Bool = false,
        closeSucceeds: Bool = true,
        loseOwnershipAfterTyping: Bool = false,
        titleReadFails: Bool = false,
        unreadableAfterOpen: Int = 0,
        titleIsMalformed: Bool = false,
        windowAppearsDuringActivation: Bool = false,
        ambiguousWindowsAfterPost: Bool = false,
        reusesBaselineWindowAfterPost: Bool = false,
        refreshesBaselineWindowWrapperAfterPost: Bool = false,
        closeLeavesWindowWithDifferentTitle: Bool = false,
        echoQuery: Bool = false,
        rowSuffix: String = "",
        ignoreSecondClear: Bool = false,
        replaceAfterFirstReading: Bool = false,
        replaceDuringSecondClear: Bool = false,
        matchingAssignment: String = "CC 98 (127)"
    ) -> Fixture {
        let builder = FakeAXRuntimeBuilder()
        let probe = Probe()
        probe.frontmost = frontmost
        let app = builder.element(1)
        let window = builder.element(2)
        let close = builder.element(3)
        let search = builder.element(4)
        let header = builder.element(5)
        let command = builder.element(6)
        let assignment = builder.element(7)
        let competingWindow = builder.element(8)
        let refreshedWindow = AXUIElementCreateApplication(pid_t(1002))

        builder.setRole(window, kAXWindowRole as String)
        builder.setAttribute(
            window,
            kAXTitleAttribute as String,
            titleIsMalformed ? 42
                : (refreshesBaselineWindowWrapperAfterPost
                    ? "Other Window"
                    : "Key Command Assignments – U.S.")
        )
        builder.setAttribute(window, "AXCloseButton", close)
        builder.setRole(close, kAXButtonRole as String)
        builder.setRole(competingWindow, kAXWindowRole as String)
        builder.setAttribute(
            competingWindow,
            kAXTitleAttribute as String,
            "Other Window"
        )
        builder.setRole(refreshedWindow, kAXWindowRole as String)
        builder.setAttribute(
            refreshedWindow,
            kAXTitleAttribute as String,
            "Key Command Assignments – Refreshed Wrapper"
        )

        builder.setRole(search, kAXTextFieldRole as String)
        builder.setAttribute(search, kAXSubroleAttribute as String, kAXSearchFieldSubrole as String)
        builder.setAttribute(search, kAXValueAttribute as String, "")
        builder.setAttribute(search, kAXFocusedAttribute as String, false)

        builder.setRole(header, kAXStaticTextRole as String)
        builder.setAttribute(header, kAXValueAttribute as String, "Control Surface")
        builder.setFrame(header, x: 500, y: 100, width: 180, height: 18)

        builder.setRole(command, kAXTextFieldRole as String)
        builder.setAttribute(command, kAXValueAttribute as String, "Toggle Metronome Click")
        builder.setFrame(command, x: 20, y: 220, width: 360, height: 18)

        builder.setRole(assignment, kAXStaticTextRole as String)
        builder.setAttribute(assignment, kAXValueAttribute as String, matchingAssignment)
        builder.setFrame(assignment, x: 500, y: 220, width: 180, height: 18)

        builder.setChildren(window, [search])
        builder.setAttribute(
            app,
            kAXWindowsAttribute as String,
            windowInitiallyOpen ? [window]
                : ((reusesBaselineWindowAfterPost || refreshesBaselineWindowWrapperAfterPost)
                    ? [refreshesBaselineWindowWrapperAfterPost ? window : competingWindow]
                    : [AXUIElement]())
        )

        @Sendable func replaceWindow() {
            builder.setAttribute(competingWindow, kAXTitleAttribute as String, "Key Command Assignments – U.S.")
            builder.setAttribute(app, kAXWindowsAttribute as String, [competingWindow])
        }

        let ax = builder.makeAXRuntime(
            appElement: app,
            attributeValueResultHandler: { element, attribute in
                if replaceAfterFirstReading, CFEqual(element, assignment),
                   attribute == (kAXValueAttribute as String) { replaceWindow() }
                guard CFEqual(element, window), attribute == (kAXTitleAttribute as String),
                      titleReadFails || (probe.optionKPosts > 0 && probe.failedTitles < unreadableAfterOpen)
                else { return nil }
                probe.failedTitles += 1
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            },
            setAttributeHandler: { element, attribute, value in
                if CFEqual(element, search) {
                    probe.searchWrites += 1
                    if replaceDuringSecondClear, !probe.typed.isEmpty,
                       attribute == (kAXValueAttribute as String) { replaceWindow() }
                }
                if ignoreSecondClear, !probe.typed.isEmpty, CFEqual(element, search),
                   attribute == (kAXValueAttribute as String) { return true }
                builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: { element, action in
                if expireOnArm, CFEqual(element, builder.element(22)), action == (kAXPressAction as String) {
                    probe.learnPresses += 1
                    builder.setAttribute(element, kAXValueAttribute as String, probe.learnPresses == 1 ? 1 : 0)
                    builder.setAttribute(builder.element(20), kAXSelectedRowsAttribute as String, [AXUIElement]())
                    return true
                }
                guard CFEqual(element, close), action == (kAXPressAction as String) else { return true }
                probe.closePresses += 1
                if closeLeavesWindowWithDifferentTitle {
                    builder.setAttribute(window, kAXTitleAttribute as String, "Other Window")
                    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
                } else if closeSucceeds {
                    builder.setAttribute(app, kAXWindowsAttribute as String, [AXUIElement]())
                }
                return true
            }
        )
        let elements = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax)
        let runtime = MIDIKeyCommandCheckSession.Runtime(
            activateLogic: {
                probe.activated += 1
                if windowAppearsDuringActivation {
                    builder.setAttribute(app, kAXWindowsAttribute as String, [window])
                }
            },
            logicIsFrontmost: { probe.frontmost },
            postOptionK: {
                probe.optionKPosts += 1
                if ambiguousWindowsAfterPost || reusesBaselineWindowAfterPost {
                    builder.setAttribute(
                        competingWindow,
                        kAXTitleAttribute as String,
                        "Key Command Assignments – Competing"
                    )
                }
                builder.setAttribute(
                    app,
                    kAXWindowsAttribute as String,
                    ambiguousWindowsAfterPost ? [window, competingWindow]
                        : (reusesBaselineWindowAfterPost ? [competingWindow]
                            : (refreshesBaselineWindowWrapperAfterPost ? [refreshedWindow] : [window]))
                )
                return true
            },
            typeText: { text, permitsKey in
                for _ in text.utf16 {
                    guard permitsKey() else { return false }
                    probe.postedUnits += 1
                    if loseFocusDuringTyping {
                        builder.setAttribute(search, kAXFocusedAttribute as String, false)
                    }
                }
                probe.typed.append(text)
                if echoQuery { builder.setAttribute(command, kAXValueAttribute as String, text + rowSuffix) }
                builder.setAttribute(search, kAXValueAttribute as String, text)
                if armedLearn || expireOnArm {
                    let outline = builder.element(20), row = builder.element(21), learn = builder.element(22)
                    let nameCell = builder.element(23), valueCell = builder.element(24), group = builder.element(25)
                    builder.setRole(outline, kAXOutlineRole as String)
                    builder.setRole(row, kAXRowRole as String)
                    builder.setRole(group, kAXGroupRole as String)
                    builder.setRole(header, kAXButtonRole as String)
                    builder.setAttribute(header, kAXSubroleAttribute as String, "AXSortButton")
                    builder.setAttribute(header, kAXTitleAttribute as String, "Control Surface")
                    builder.setRole(command, kAXStaticTextRole as String)
                    builder.setRole(learn, kAXCheckBoxRole as String)
                    builder.setAttribute(learn, kAXTitleAttribute as String, "Learn New Assignment")
                    builder.setAttribute(learn, kAXEnabledAttribute as String, true)
                    builder.setAttribute(learn, kAXValueAttribute as String, armedLearn ? 1 : 0)
                    builder.setAttribute(outline, kAXSelectedRowsAttribute as String, [row])
                    builder.setRole(nameCell, kAXCellRole as String)
                    builder.setRole(valueCell, kAXCellRole as String)
                    builder.setChildren(nameCell, [command])
                    builder.setChildren(valueCell, [assignment])
                    builder.setChildren(row, [nameCell, valueCell])
                    builder.setChildren(group, [header])
                    builder.setChildren(outline, [row, group])
                    builder.setChildren(window, [search, outline, learn])
                } else {
                    builder.setChildren(window, [search, header, command, assignment])
                }
                if loseOwnershipAfterTyping { probe.ownsGate = false }
                return true
            },
            sleep: { _ in },
            isCancelled: { expireOnArm && probe.learnPresses > 0 },
            ownsGate: { probe.ownsGate },
            uiLocale: { uiLocale },
            ax: ax,
            elements: elements
        )
        return Fixture(builder: builder, app: app, window: window, probe: probe, runtime: runtime)
    }

    @Test(arguments: [true, false])
    func replacementWindowStopsTheNextLookup(beforeClear: Bool) {
        let fixture = fixture(
            replaceAfterFirstReading: beforeClear,
            replaceDuringSecondClear: !beforeClear
        )
        let outcome = MIDIKeyCommandCheckSession.inspect(
            entries: MIDIKeyCommandBindingCatalog.checkEntries, runtime: fixture.runtime
        )
        #expect(outcome == .failed(stage: beforeClear ? "search_field" : "search_focus", cleanupConfirmed: true))
        #expect(fixture.probe.typed == ["Toggle Metronome Click"])
        #expect(fixture.probe.searchWrites == (beforeClear ? 2 : 3))
        #expect(fixture.probe.closePresses == 0)
    }

    @Test(arguments: [("ko-KR", "…"), ("en-US", "…"), ("de-DE", "\u{00A0}…")])
    func onlyBounceAcceptsTheDialogEllipsisOnTheExactLocalizedRow(locale: String, suffix: String) {
        let fixture = fixture(uiLocale: locale, echoQuery: true, rowSuffix: suffix)
        let entries = MIDIKeyCommandBindingCatalog.checkEntries
        let outcome = MIDIKeyCommandCheckSession.inspect(entries: entries, runtime: fixture.runtime)
        #expect(outcome == .inspected(entries.map {
            $0.operation == "edit.bounce_in_place" ? .conflicting : .unknownCommand
        }))
        #expect(fixture.probe.typed.count == entries.count)
    }

    @Test func bounceAcceptsOnlyTheMeasuredRowForTheCurrentLocale() throws {
        let query = try #require(AXLocaleValues.midiCommandBounceInPlace["de-DE"])
        let row = try #require(AXLocaleValues.midiCommandBounceInPlaceRow["de-DE"])
        #expect(row == query + "\u{00A0}…")
        let names = MIDIKeyCommandCheckSession.commandNames(
            operation: "edit.bounce_in_place", query: query, locale: "de-DE"
        )
        #expect(names == [query, row])
        #expect(!names.contains(query + "…"))
    }

    @Test(arguments: ["zz-ZZ", "fr-FR"])
    func bounceWithoutAMeasuredRowAcceptsOnlyTheQuery(locale: String) {
        let query = AXLocaleValues.midiCommandBounceInPlace[locale] ?? "Fixture"
        let names = MIDIKeyCommandCheckSession.commandNames(
            operation: "edit.bounce_in_place", query: query, locale: locale
        )
        #expect(names == [query])
        #expect(!names.contains(query + "…"))
    }

    @Test func catalogUsesOneOwnedWindowAndClassifiesEachRowAgainstItsOwnCC() {
        let fixture = fixture(uiLocale: "ko-KR", echoQuery: true)
        let entries = MIDIKeyCommandBindingCatalog.checkEntries
        let outcome = MIDIKeyCommandCheckSession.inspect(entries: entries, runtime: fixture.runtime)
        #expect(outcome == .inspected(entries.map { $0.cc == 98 ? .matchingLabelUnverifiedSource : .conflicting }))
        #expect(fixture.probe.typed == entries.compactMap {
            MIDIKeyCommandBindingCatalog.searchQuery(for: $0, locale: "ko-KR")
        })
        #expect(fixture.probe.optionKPosts == 1)
        #expect(fixture.probe.closePresses == 1)
    }

    @Test func ignoredClearStopsBeforeTypingTheNextQuery() {
        let fixture = fixture(ignoreSecondClear: true)
        let outcome = MIDIKeyCommandCheckSession.inspect(
            entries: MIDIKeyCommandBindingCatalog.checkEntries, runtime: fixture.runtime
        )
        #expect(outcome == .failed(stage: "search_focus", cleanupConfirmed: true))
        #expect(fixture.probe.typed.count == 1)
        #expect(fixture.probe.closePresses == 1)
    }

    @Test func staleMetronomeRowCannotAnswerAnotherQuery() {
        let fixture = fixture()
        let outcome = MIDIKeyCommandCheckSession.inspect(
            entries: Array(MIDIKeyCommandBindingCatalog.checkEntries.prefix(2)), runtime: fixture.runtime
        )
        #expect(outcome == .inspected([.matchingLabelUnverifiedSource, .unknownCommand]))
    }

    @Test func checkOpensFreshWindowTypesLocaleQueryReadsExactAssignmentAndCloses() throws {
        let fixture = fixture()
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .inspected([.matchingLabelUnverifiedSource]))
        #expect(fixture.probe.activated == 1)
        #expect(fixture.probe.optionKPosts == 1)
        #expect(fixture.probe.typed == ["Toggle Metronome Click"])
        #expect(fixture.probe.closePresses == 1)
    }

    @Test(arguments: [1, 100])
    func openingWaitsForReadableIdentityWithoutReposting(failures: Int) throws {
        let fixture = fixture(unreadableAfterOpen: failures)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)
        #expect(fixture.probe.optionKPosts == 1)
        if failures == 1 {
            #expect(outcome == .inspected([.matchingLabelUnverifiedSource]))
            #expect(fixture.probe.closePresses == 1)
        } else {
            #expect(outcome == .failed(stage: "key_commands_window_unreadable_title", cleanupConfirmed: false))
            #expect(fixture.probe.searchWrites == 0)
            #expect(fixture.probe.closePresses == 0)
        }
    }

    @Test func preExistingKeyCommandsWindowIsNeverFilteredOrClosed() throws {
        let fixture = fixture(windowInitiallyOpen: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "key_commands_in_use", cleanupConfirmed: true))
        #expect(fixture.probe.activated == 0)
        #expect(fixture.probe.optionKPosts == 0)
        #expect(fixture.probe.typed.isEmpty)
        #expect(fixture.probe.closePresses == 0)
    }

    @Test func unsupportedLocaleRefusesBeforeActivationOrKeyPost() throws {
        let fixture = fixture(uiLocale: "nl-NL")
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "command_name_unknown_for_locale", cleanupConfirmed: true))
        #expect(fixture.probe.activated == 0)
        #expect(fixture.probe.optionKPosts == 0)
        #expect(fixture.probe.typed.isEmpty)
    }

    @Test func unreadableExistingWindowTitleFailsClosedBeforeAnyInput() throws {
        let fixture = fixture(windowInitiallyOpen: true, titleReadFails: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "key_commands_window_unreadable", cleanupConfirmed: true))
        #expect(fixture.probe.activated == 0)
        #expect(fixture.probe.optionKPosts == 0)
        #expect(fixture.probe.typed.isEmpty)
        #expect(fixture.probe.closePresses == 0)
    }

    @Test func malformedExistingWindowTitleFailsClosedBeforeAnyInput() throws {
        let fixture = fixture(windowInitiallyOpen: true, titleIsMalformed: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "key_commands_window_unreadable", cleanupConfirmed: true))
        #expect(fixture.probe.activated == 0)
        #expect(fixture.probe.optionKPosts == 0)
        #expect(fixture.probe.typed.isEmpty)
        #expect(fixture.probe.closePresses == 0)
    }

    @Test func windowAppearingDuringActivationIsNotToggledOrAdopted() throws {
        let fixture = fixture(windowAppearsDuringActivation: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "key_commands_in_use", cleanupConfirmed: true))
        #expect(fixture.probe.activated == 1)
        #expect(fixture.probe.optionKPosts == 0)
        #expect(fixture.probe.typed.isEmpty)
        #expect(fixture.probe.closePresses == 0)
    }

    @Test func multiplePostKeyCandidatesAreNeverFilteredOrClosed() throws {
        let fixture = fixture(ambiguousWindowsAfterPost: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "key_commands_window_ambiguous", cleanupConfirmed: false))
        #expect(fixture.probe.optionKPosts == 1)
        #expect(fixture.probe.typed.isEmpty)
        #expect(fixture.probe.closePresses == 0)
    }

    @Test func postKeyCandidateMustHaveANewWindowIdentity() throws {
        let fixture = fixture(reusesBaselineWindowAfterPost: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(
            stage: "key_commands_window_identity_mismatch",
            cleanupConfirmed: false
        ))
        #expect(fixture.probe.optionKPosts == 1)
        #expect(fixture.probe.typed.isEmpty)
        #expect(fixture.probe.closePresses == 0)
    }

    @Test func equivalentRefreshedWrapperCannotMakeABaselineWindowLookNew() throws {
        let fixture = fixture(refreshesBaselineWindowWrapperAfterPost: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(
            stage: "key_commands_window_identity_mismatch",
            cleanupConfirmed: false
        ))
        #expect(fixture.probe.optionKPosts == 1)
        #expect(fixture.probe.typed.isEmpty)
        #expect(fixture.probe.closePresses == 0)
    }

    @Test func failedActivationCannotPostOptionK() async throws {
        let f = fixture(frontmost: false)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let result = await MIDIKeyCommandCheckSession.learn(entry: entry, runtime: f.runtime) { _, _ in
            Issue.record("Unexpected MIDI send")
        }
        #expect(result == .failed(stage: "open_key_commands", cleanupConfirmed: true, writeAttempted: false))
        #expect(f.probe.optionKPosts == 0)
        #expect(f.probe.typed.isEmpty)
        #expect(f.probe.closePresses == 0)
    }

    @Test func losingSearchFocusStopsTheNextKey() throws {
        let f = fixture(loseFocusDuringTyping: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: f.runtime)
        #expect(outcome == .failed(stage: "search_type", cleanupConfirmed: true))
        #expect(f.probe.postedUnits == 1)
    }

    @Test func expiredLearnDisarmsAndClosesItsOwnWindowWithoutSending() async throws {
        let f = fixture(expireOnArm: true, matchingAssignment: "")
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let outcome = await MIDIKeyCommandCheckSession.learn(entry: entry, runtime: f.runtime) { _, _ in
            Issue.record("Expired setup sent MIDI")
        }
        #expect(outcome == .failed(stage: "ownership_lost", cleanupConfirmed: true, writeAttempted: true))
        #expect(f.probe.learnPresses == 2)
        #expect(f.probe.closePresses == 1)
    }

    @Test func alreadyArmedLearnLeavesTheWindowOpen() async throws {
        let f = fixture(armedLearn: true, matchingAssignment: "")
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
        let outcome = await MIDIKeyCommandCheckSession.learn(entry: entry, runtime: f.runtime) { _, _ in
            Issue.record("Unexpected MIDI send")
        }
        #expect(outcome == .failed(stage: "learn_unavailable", cleanupConfirmed: false, writeAttempted: false))
        #expect(f.probe.closePresses == 0)
    }

    @Test func failedCloseCannotPublishAnInspection() throws {
        let fixture = fixture(closeSucceeds: false)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "close_key_commands", cleanupConfirmed: false))
        #expect(fixture.probe.typed == ["Toggle Metronome Click"])
        #expect(fixture.probe.closePresses == 1)
    }

    @Test func titleChangeCannotMakeAStillPresentOwnedWindowLookClosed() throws {
        let fixture = fixture(closeLeavesWindowWithDifferentTitle: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "close_key_commands", cleanupConfirmed: false))
        #expect(fixture.probe.typed == ["Toggle Metronome Click"])
        #expect(fixture.probe.closePresses == 1)
    }

    @Test func matchingLabelRemainsSourceUnverified() throws {
        let fixture = fixture(matchingAssignment: "CC 98 (127)")
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .inspected([.matchingLabelUnverifiedSource]))
    }

    @Test func ownershipLossAfterTypingDoesNotPerformAnUnauthorizedClose() throws {
        let fixture = fixture(loseOwnershipAfterTyping: true)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .failed(stage: "ownership_lost", cleanupConfirmed: false))
        #expect(fixture.probe.typed == ["Toggle Metronome Click"])
        #expect(fixture.probe.closePresses == 0)
    }

    @Test(arguments: [
        ("", MIDIKeyCommandSetup.Inspection.missing),
        ("1", MIDIKeyCommandSetup.Inspection.provisional),
        ("CC 97 (127)", MIDIKeyCommandSetup.Inspection.conflicting),
    ])
    func mapsVisibleAssignmentStatesWithoutPromotingReadiness(
        raw: String,
        expected: MIDIKeyCommandSetup.Inspection
    ) throws {
        let fixture = fixture(matchingAssignment: raw)
        let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

        let outcome = MIDIKeyCommandCheckSession.inspect(entries: [entry], runtime: fixture.runtime)

        #expect(outcome == .inspected([expected]))
    }
}
