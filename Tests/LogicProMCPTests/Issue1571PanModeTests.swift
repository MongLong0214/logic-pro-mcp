@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1571: a strip's pan mode, from the AX shapes read live on Logic 13.0 (ko-KR, en-US, de-DE).
/// The slider descriptions below are the measured localized ones and are deliberately varied:
/// the classifier must not depend on them.
@Suite("Issue #1571 — mixer strip pan mode")
struct Issue1571PanModeTests {

    private func knob(_ b: FakeAXRuntimeBuilder, _ id: Int, description: String, readout: String?) -> AXUIElement {
        let slider = b.element(id)
        b.setAttribute(slider, kAXRoleAttribute as String, kAXSliderRole as String)
        b.setAttribute(slider, kAXDescriptionAttribute as String, description)
        if let readout {
            let text = b.element(id + 1)
            b.setAttribute(text, kAXRoleAttribute as String, kAXStaticTextRole as String)
            b.setAttribute(text, kAXDescriptionAttribute as String, readout)
            b.setChildren(slider, [text])
        }
        return slider
    }

    private func mode(_ b: FakeAXRuntimeBuilder, strip: AXUIElement, pan: AXUIElement?,
                      readback: ChannelStripState.ScalarReadback? = nil,
                      runtime: AXHelpers.Runtime? = nil) -> PanModeObservation {
        AXLogicProElements.panModeObservation(strip: strip, panControl: pan, panReadback: readback,
                                              runtime: runtime ?? b.makeAXRuntime())
    }

    @Test("ko Pan/Balance knob (패닝 / knob readout) is pan_balance")
    func balance() {
        let b = FakeAXRuntimeBuilder()
        let pan = knob(b, 15710, description: "패닝", readout: "knob readout")
        let strip = b.element(15700); b.setChildren(strip, [pan])
        #expect(mode(b, strip: strip, pan: pan) == .init(state: .observed, mode: "pan_balance"))
    }

    @Test("Stereo Pan knob (panner readout) is stereo_pan in every locale description")
    func stereo() {
        for (i, description) in ["스테레오 패닝", "stereo pan", "Stereo-Panorama"].enumerated() {
            let b = FakeAXRuntimeBuilder()
            let pan = knob(b, 15720 + 10 * i, description: description, readout: "panner readout")
            let strip = b.element(15700); b.setChildren(strip, [pan])
            #expect(mode(b, strip: strip, pan: pan) == .init(state: .observed, mode: "stereo_pan"))
        }
    }

    @Test("Binaural: no slider, an AXLayoutArea described pan")
    func binaural() {
        let b = FakeAXRuntimeBuilder()
        let area = b.element(15760)
        b.setAttribute(area, kAXRoleAttribute as String, "AXLayoutArea")
        b.setAttribute(area, kAXDescriptionAttribute as String, "pan")
        let strip = b.element(15700); b.setChildren(strip, [area])
        #expect(mode(b, strip: strip, pan: nil, readback: .noControl) == .init(state: .observed, mode: "binaural"))
    }

    @Test("an unfamiliar readout is unrecognized, not balance")
    func unfamiliar() {
        let b = FakeAXRuntimeBuilder()
        let pan = knob(b, 15770, description: "pan", readout: "surround readout")
        let strip = b.element(15700); b.setChildren(strip, [pan])
        #expect(mode(b, strip: strip, pan: pan) == .init(state: .unrecognized))
        let bare = knob(b, 15780, description: "pan", readout: nil)
        #expect(mode(b, strip: strip, pan: bare) == .init(state: .unrecognized))
    }

    @Test("absent only when the census proved it; a failed read is unreadable")
    func absentVersusUnreadable() {
        let b = FakeAXRuntimeBuilder()
        let strip = b.element(15700); b.setChildren(strip, [])
        #expect(mode(b, strip: strip, pan: nil, readback: .noControl) == .init(state: .noControl))
        #expect(mode(b, strip: strip, pan: nil, readback: nil) == .init(state: .unreadable))

        let pan = knob(b, 15790, description: "패닝", readout: "knob readout")
        let failing = b.makeAXRuntime(childrenResultHandler: { element in
            CFEqual(element, pan) ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(mode(b, strip: strip, pan: pan, runtime: failing) == .init(state: .unreadable))
    }

    @Test("stereo_pan carries spread null with a reason; other modes carry no spread")
    func wire() throws {
        let stereo = String(decoding: try JSONEncoder().encode(PanModeObservation(state: .observed, mode: "stereo_pan")), as: UTF8.self)
        #expect(stereo.contains("\"spread\":null"))
        #expect(stereo.contains("\"spread_reason\":\"spread_not_exposed_by_accessibility\""))
        let balance = String(decoding: try JSONEncoder().encode(PanModeObservation(state: .observed, mode: "pan_balance")), as: UTF8.self)
        #expect(!balance.contains("spread"))
        var strip = ChannelStripState(trackIndex: 0, volume: 0, pan: 0)
        strip.panModeObservation = .init(state: .unreadable)
        let json = String(decoding: try JSONEncoder().encode(strip), as: UTF8.self)
        #expect(json.contains("\"pan_mode\":{\"state\":\"unreadable\"}"))
    }
}
