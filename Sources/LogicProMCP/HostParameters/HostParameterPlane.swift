/// The surfaces a plug-in parameter can be written on, best first.
///
/// Logic's OSC surface names the selected track, its inserts, the plug-in in focus and each parameter, and
/// answers every write with its own text, on any track of the project. Mackie is explicit-only (#862). Its bounded Channel EQ
/// write needs a fresh bank walk, a Select probe and independent Mixer and editor reads on each call.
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
