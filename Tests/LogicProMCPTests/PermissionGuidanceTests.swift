import Foundation
import Testing
@testable import LogicProMCP

struct PermissionGuidanceTests {
    private func os(_ major: Int, _ minor: Int) -> OperatingSystemVersion {
        OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
    }

    @Test func beforeMacOS27_3KeepsAccessibility() {
        for v in [os(26, 4), os(27, 0), os(27, 2)] {
            #expect(PermissionGuidance.controlSettingsPath(v) == "System Settings > Privacy & Security > Accessibility")
        }
    }

    @Test func fromMacOS27_3NamesAppProtectionOverride() {
        for v in [os(27, 3), os(27, 4), os(28, 0)] {
            let path = PermissionGuidance.controlSettingsPath(v)
            #expect(path.contains("System & App Protection Override"))
            #expect(path.contains("confirmed by one user on 27.3.1, not by the maintainers"))
            #expect(!path.hasSuffix("> Accessibility"))
        }
    }
}
