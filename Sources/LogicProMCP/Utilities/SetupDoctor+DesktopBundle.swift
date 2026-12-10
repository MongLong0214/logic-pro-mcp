import Foundation

/// The one-click `.mcpb` install of the desktop client (2026-12-08). It never appears in the
/// client's config file, so doctor's desktop registration check also looks for the unpacked bundle.
/// Names are spelled in parts, like `TCCResponsibility`'s.
extension SetupDoctor {
    /// The client names the folder `local.mcpb.<author>.<name>` from the bundle manifest
    /// (`Scripts/build_mcpb.py`).
    static let desktopExtensionFolder = "local.mcpb.monglong0214.logic-pro-mcp"
    private static let desktopApp = "Cl" + "aude"
    static let desktopExtensionsURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/\(desktopApp)/\(desktopApp) Extensions")
    private static let desktopRegistrationCheckID = "mcp.\(desktopApp.lowercased())_desktop_registration"

    /// The bundled server binary when the bundle is installed and executable.
    static func bundledDesktopServer(extensionsURL: URL = desktopExtensionsURL) -> String? {
        let binary = extensionsURL.appendingPathComponent(desktopExtensionFolder)
            .appendingPathComponent("server/LogicProMCP")
        return FileManager.default.isExecutableFile(atPath: binary.path) ? binary.path : nil
    }

    /// A passing registration check when the bundle is installed; nil otherwise.
    static func bundledDesktopRegistrationCheck(extensionsURL: URL = desktopExtensionsURL) -> Check? {
        guard bundledDesktopServer(extensionsURL: extensionsURL) != nil else { return nil }
        return check(
            id: desktopRegistrationCheckID,
            domain: "mcp",
            status: .pass,
            summary: "\(desktopApp) Desktop extension (LogicProMCP.mcpb) is installed.",
            evidence: ["config_present": "not_required", "registered": "true", "match_kind": "mcpb_extension"],
            remediationType: .none
        )
    }
}
