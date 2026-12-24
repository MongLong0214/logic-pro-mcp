@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1571: a strip's pan mode, from the AX shapes read live on Logic 13.0 (ko-KR, en-US, de-DE).
/// Slider descriptions are deliberately varied or omitted: the mode must come from the readout
/// child / layout area, not from localized text or from the scalar slider pick.
@Suite("Issue #1571 — mixer strip pan mode")
struct Issue1571PanModeTests {

    private func slider(_ b: FakeAXRuntimeBuilder, _ id: Int, description: String?, readout: String?,
                        range: (Double, Double) = (-64, 63)) -> AXUIElement {
        let s = b.element(id)
        b.setAttribute(s, kAXRoleAttribute as String, kAXSliderRole as String)
        if let description { b.setAttribute(s, kAXDescriptionAttribute as String, description) }
        b.setAttribute(s, kAXMinValueAttribute as String, range.0)
        b.setAttribute(s, kAXMaxValueAttribute as String, range.1)
        b.setAttribute(s, kAXValueAttribute as String, 0.0)
        if let readout {
            let t = b.element(id + 1)
            b.setAttribute(t, kAXRoleAttribute as String, kAXStaticTextRole as String)
            b.setAttribute(t, kAXDescriptionAttribute as String, readout)
            b.setChildren(s, [t])
        } else { b.setChildren(s, []) }
        return s
    }

    private func area(_ b: FakeAXRuntimeBuilder, _ id: Int, description: String?) -> AXUIElement {
        let a = b.element(id)
        b.setAttribute(a, kAXRoleAttribute as String, "AXLayoutArea")
        if let description { b.setAttribute(a, kAXDescriptionAttribute as String, description) }
        b.setChildren(a, [])
        return a
    }

    private func strip(_ b: FakeAXRuntimeBuilder, _ id: Int, _ children: [AXUIElement]) -> AXUIElement {
        let s = b.element(id)
        b.setAttribute(s, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setChildren(s, children)
        return s
    }

    private func classify(_ b: FakeAXRuntimeBuilder, _ s: AXUIElement, censusNoPan: Bool = false,
                          scalar: ChannelStripState.ScalarReadback?? = nil,
                          runtime: AXHelpers.Runtime? = nil) -> PanModeObservation {
        let census: ChannelStripState.ScalarReadback? = scalar ?? (censusNoPan ? .noControl
            : .observed(raw: 0, minimum: -64, maximum: 63))
        return AXLogicProElements.panModeObservation(strip: s, scalarPan: census,
                                              runtime: runtime ?? b.makeAXRuntime())
    }

    @Test("Pan/Balance and Stereo Pan are read from the readout child whatever the slider says")
    func readouts() {
        let b = FakeAXRuntimeBuilder()
        let vol = slider(b, 15701, description: "Lautstärke-Fader", readout: nil, range: (0, 233))
        let s1 = strip(b, 15700, [vol, slider(b, 15710, description: "패닝", readout: "knob readout")])
        #expect(classify(b, s1) == .init(state: .observed, mode: "pan_balance"))
        let s2 = strip(b, 15720, [vol, slider(b, 15730, description: nil, readout: "panner readout")])
        #expect(classify(b, s2) == .init(state: .observed, mode: "stereo_pan"))
    }

    @Test("Binaural is found directly or one level deeper")
    func binaural() {
        let b = FakeAXRuntimeBuilder()
        let vol = slider(b, 15741, description: "Volume", readout: nil, range: (0, 233))
        let s1 = strip(b, 15740, [vol, area(b, 15742, description: "pan")])
        #expect(classify(b, s1, censusNoPan: true) == .init(state: .observed, mode: "binaural"))
        let group = b.element(15751)
        b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setChildren(group, [area(b, 15752, description: "pan")])
        let s2 = strip(b, 15750, [vol, group])
        #expect(classify(b, s2, censusNoPan: true) == .init(state: .observed, mode: "binaural"))
    }

    @Test("an area whose description is noValue is unreadable, not no_control")
    func areaWithoutDescription() {
        let b = FakeAXRuntimeBuilder()
        let vol = slider(b, 15761, description: "Volume", readout: nil, range: (0, 233))
        let unnamed = area(b, 15762, description: nil)
        let s = strip(b, 15760, [vol, unnamed])
        let rt = b.makeAXRuntime(attributeValueResultHandler: { element, attribute in
            attribute == kAXDescriptionAttribute as String && CFEqual(element, unnamed)
                ? .failure(AXHelpers.AXStatusError(raw: AXError.noValue.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(classify(b, s, censusNoPan: true, runtime: rt) == .init(state: .unreadable))
    }

    @Test("no_control only when nothing is unresolved and the scalar census found no pan")
    func absence() {
        let b = FakeAXRuntimeBuilder()
        let vol = slider(b, 15771, description: "Volume", readout: nil, range: (0, 233))
        let s = strip(b, 15770, [vol])
        #expect(classify(b, s, censusNoPan: true) == .init(state: .noControl))
        #expect(classify(b, s, censusNoPan: false) == .init(state: .unrecognized))
        #expect(classify(b, s, scalar: .some(nil)) == .init(state: .unreadable))
        let failing = b.makeAXRuntime(childrenResultHandler: { element in
            CFEqual(element, s) ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(classify(b, s, censusNoPan: true, runtime: failing) == .init(state: .unreadable))
    }

    @Test("a send knob that also carries a readout is set aside by the measured pan range")
    func sendKnobWithReadout() {
        let b = FakeAXRuntimeBuilder()
        let send = slider(b, 15781, description: "Send-Regler", readout: "knob readout", range: (0, 127))
        let s = strip(b, 15780, [send, slider(b, 15790, description: "Stereobalance", readout: "panner readout")])
        #expect(classify(b, s) == .init(state: .observed, mode: "stereo_pan"))
    }

    /// PAN-04: the real stereo-pan readout fails to read; the send knob (knob readout, 0...127)
    /// must not become pan_balance.
    @Test("a failed pan readout with a send knob beside it is unreadable")
    func failedReadoutBesideSendKnob() {
        let b = FakeAXRuntimeBuilder()
        let send = slider(b, 15821, description: "Send-Regler", readout: "knob readout", range: (0, 127))
        let pan = slider(b, 15823, description: "Stereobalance", readout: "panner readout")
        let readout = b.element(15824)
        let s = strip(b, 15820, [send, pan])
        let rt = b.makeAXRuntime(attributeValueResultHandler: { element, attribute in
            attribute == kAXDescriptionAttribute as String && CFEqual(element, readout)
                ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(classify(b, s, runtime: rt) == .init(state: .unreadable))
        // A readout slider whose range cannot be read is unreadable, never a mode.
        let unranged = slider(b, 15830, description: nil, readout: "knob readout")
        let s2 = strip(b, 15829, [unranged])
        let rt2 = b.makeAXRuntime(attributeValueResultHandler: { element, attribute in
            attribute == kAXMinValueAttribute as String && CFEqual(element, unranged)
                ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(classify(b, s2, runtime: rt2) == .init(state: .unreadable))
        // Only a send knob: no panner-like element; the census decides.
        let s3 = strip(b, 15831, [send])
        #expect(classify(b, s3, censusNoPan: true) == .init(state: .noControl))
    }

    /// PAN-BOUNDARY: a readable Balance knob plus a Binaural area below the depth-4 walk boundary.
    /// The walk is incomplete, so no definite mode may be published.
    @Test("a visible panner beside a branch deeper than the walk is unreadable")
    func competingPannerBelowWalkBoundary() {
        let b = FakeAXRuntimeBuilder()
        let pan = slider(b, 15861, description: "Balance", readout: "knob readout")
        let deep = area(b, 15870, description: "pan")
        var node = deep
        for id in stride(from: 15869, through: 15866, by: -1) {
            let g = b.element(id)
            b.setAttribute(g, kAXRoleAttribute as String, kAXGroupRole as String)
            b.setChildren(g, [node])
            node = g
        }
        let s = strip(b, 15860, [pan, node])
        #expect(classify(b, s) == .init(state: .unreadable))
    }

    /// ROUND1-ESCAPE: a Binaural area whose AXRole reads empty must not let the Balance knob win.
    @Test("an empty role beside a visible panner is unreadable")
    func emptyRoleBesidePanner() {
        let b = FakeAXRuntimeBuilder()
        let pan = slider(b, 15881, description: "Balance", readout: "knob readout")
        let a = area(b, 15883, description: "pan")
        b.setAttribute(a, kAXRoleAttribute as String, "")
        #expect(classify(b, strip(b, 15880, [pan, a])) == .init(state: .unreadable))
    }

    @Test("an unfamiliar graphic panner or readout is unrecognized, never no_control")
    func unfamiliarPanner() {
        let b = FakeAXRuntimeBuilder()
        let vol = slider(b, 15841, description: "Volume", readout: nil, range: (0, 233))
        let s1 = strip(b, 15840, [vol, area(b, 15842, description: "surround panner")])
        #expect(classify(b, s1, censusNoPan: true) == .init(state: .unrecognized))
        let s2 = strip(b, 15843, [vol, slider(b, 15844, description: nil, readout: "spatial readout")])
        #expect(classify(b, s2, censusNoPan: true) == .init(state: .unrecognized))
    }

    /// PAN-01: the Help-less capture path, a German strip with an extra send slider and an AXValue
    /// failure on the pan slider. The scalar pick fails; the mode must not.
    @Test("through readChannelStrips without Help, an extra slider and a failed AXValue do not hide the mode")
    func capturePath() throws {
        let b = FakeAXRuntimeBuilder()
        let window = b.element(15800), mixer = b.element(15801)
        let vol = slider(b, 15811, description: "Lautstärke-Fader", readout: nil, range: (0, 233))
        let send = slider(b, 15813, description: "Send-Regler", readout: nil, range: (0, 127))
        let pan = slider(b, 15815, description: "Stereobalance", readout: "panner readout")
        let s = strip(b, 15810, [vol, send, pan])
        let runtime = b.makeLogicRuntime(attributeValueResultHandler: { element, attribute in
            if attribute == kAXHelpAttribute as String { return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) }
            if attribute == kAXValueAttribute as String, CFEqual(element, pan) {
                return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
            }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let states = try #require(AccessibilityChannel.readChannelStrips(from: [s], runtime: runtime,
            window: window, mixer: mixer, readingPlugins: false, readingRouting: false,
            readingScalarHelp: false, stoppingWhen: { false }))
        #expect(states.first?.panModeObservation == .init(state: .observed, mode: "stereo_pan"))
    }

    @Test("stereo_pan carries spread null with a reason; other modes carry no spread")
    func wire() throws {
        let stereo = String(decoding: try JSONEncoder().encode(PanModeObservation(state: .observed, mode: "stereo_pan")), as: UTF8.self)
        #expect(stereo.contains("\"spread\":null"))
        #expect(stereo.contains("\"spread_reason\":\"spread_not_exposed_by_accessibility\""))
        let balance = String(decoding: try JSONEncoder().encode(PanModeObservation(state: .observed, mode: "pan_balance")), as: UTF8.self)
        #expect(!balance.contains("spread"))
        var strip = ChannelStripState(trackIndex: 0, levelDB: "0.0", pan: 0)
        strip.panModeObservation = .init(state: .unreadable)
        let json = String(decoding: try JSONEncoder().encode(strip), as: UTF8.self)
        #expect(json.contains("\"pan_mode\":{\"state\":\"unreadable\"}"))
    }
}
