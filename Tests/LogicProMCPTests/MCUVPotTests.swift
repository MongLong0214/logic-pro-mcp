import Foundation
import Testing
@testable import LogicProMCP

// V-Pot LED-ring decoder (#1).

// MARK: - Pure decoder / encoder round-trip

@Test func testVPotEncodeDecodeRoundtrip() {
    // Centre LED → position 6 → pan 0.0
    let centre = MCUProtocol.decodeVPotLEDRing(cc: 0x30, value: 0x06)
    #expect(centre?.position == 6)
    #expect(centre?.strip == 0)
    #expect(MCUProtocol.vpotPositionToPan(6) == 0.0)

    // Hard left → position 0 → pan -1.0
    let left = MCUProtocol.decodeVPotLEDRing(cc: 0x31, value: 0x00)
    #expect(left?.position == 0)
    #expect(left?.strip == 1)
    #expect(MCUProtocol.vpotPositionToPan(0) == -1.0)

    // Hard right → position 11 → pan +1.0
    let right = MCUProtocol.decodeVPotLEDRing(cc: 0x37, value: 0x0B)
    #expect(right?.position == 11)
    #expect(right?.strip == 7)
    #expect(MCUProtocol.vpotPositionToPan(11) == 1.0)

    // Centre indicator bit (0x40) is preserved without affecting position.
    let withCenter = MCUProtocol.decodeVPotLEDRing(cc: 0x30, value: 0x46)
    #expect(withCenter?.position == 6)
    #expect((withCenter?.center)!)

    // Mode bits (0x10..0x30) are decoded for diagnostic completeness.
    #expect(MCUProtocol.decodeVPotLEDRing(cc: 0x30, value: 0x06)?.mode == .singleDot)
    #expect(MCUProtocol.decodeVPotLEDRing(cc: 0x30, value: 0x16)?.mode == .boostCut)
    #expect(MCUProtocol.decodeVPotLEDRing(cc: 0x30, value: 0x26)?.mode == .wrap)
    #expect(MCUProtocol.decodeVPotLEDRing(cc: 0x30, value: 0x36)?.mode == .spread)

    // Out-of-range CCs return nil so the parser doesn't false-route timecode
    // (CC 0x40+) through the V-Pot decoder.
    #expect(MCUProtocol.decodeVPotLEDRing(cc: 0x2F, value: 0x06) == nil)
    #expect(MCUProtocol.decodeVPotLEDRing(cc: 0x38, value: 0x06) == nil)
    #expect(MCUProtocol.decodeVPotLEDRing(cc: 0x40, value: 0x06) == nil)

    // panToVPotPosition is the inverse mapping used by tests / round-trip.
    #expect(MCUProtocol.panToVPotPosition(0.0) == 6)
    #expect(MCUProtocol.panToVPotPosition(-1.0) == 0)
    #expect(MCUProtocol.panToVPotPosition(1.0) == 11)
    // Round-trip on each discrete LED position.
    for pos in 0...11 {
        let pan = MCUProtocol.vpotPositionToPan(pos)
        #expect(MCUProtocol.panToVPotPosition(pan) == pos,
                "round-trip mismatch at position \(pos): pan=\(pan), back=\(MCUProtocol.panToVPotPosition(pan))")
    }
}
