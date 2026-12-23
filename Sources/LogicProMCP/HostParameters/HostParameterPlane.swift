/// The surfaces a plug-in parameter can be written on, best first.
///
/// Logic's OSC surface names the selected track, its inserts, the plug-in in focus and each parameter, and
/// answers every write with its own text, on any track of the project. The Mackie plug-in page is not listed:
/// its strip numbers follow a bank Logic moves by itself and does not report, and its display shows six
/// letters of a name, so a strip cannot be proved to be the track that was asked for (#862).
enum PluginParameterProvider: Int, Codable, Comparable, Sendable {
    case oscSurface = 0
    case controlsViewAX = 1
    case separateAUInstance = 2
    case pixelGUI = 3

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var canHostVerifiedWrite: Bool {
        self == .oscSurface || self == .controlsViewAX
    }
}

func preferredHostPlane(
    available: Set<PluginParameterProvider>
) -> PluginParameterProvider? {
    available.filter(\.canHostVerifiedWrite).min()
}
