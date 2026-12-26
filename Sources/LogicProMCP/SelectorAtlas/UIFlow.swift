/// Native definitions projected by Scripts/ui_flows.py alongside the router's ordered
/// channels. The shipped binary never has to locate a writable copy of docs/.
enum UIFlow {
    struct Button: Sendable {
        let operation: OperationID
        let name: String
        let labels: AXLocalePolicy.LabelSet
        let reportAs: String
        /// nil means invert the observed value. Play and Record request an absolute state.
        let desired: Bool?

        init(_ operation: OperationID, _ name: String, _ labels: AXLocalePolicy.LabelSet,
             _ desired: Bool?, reportCanonical: Bool = false) {
            self.operation = operation
            self.name = name
            self.labels = labels
            self.desired = desired
            reportAs = reportCanonical ? labels.canonical : name
        }
    }

    // The receipt's control name is an API contract (#255).
    static let buttons = [
        Button(.transportToggleCycle, AXLocalePolicy.cycleRangeLabel.canonical, AXLocalePolicy.transportCycleControl, nil),
        Button(.transportToggleMetronome, "Metronome", AXLocalePolicy.transportMetronomeControl, nil),
        Button(.transportToggleCountIn, "CountIn", AXLocalePolicy.transportCountInControl, nil, reportCanonical: true),
        Button(.transportToggleAutopunch, "AutoPunch", AXLocalePolicy.transportAutopunchControl, nil, reportCanonical: true),
        Button(.transportPlay, "Play", AXLocalePolicy.transportPlayControl, true),
        Button(.transportRecord, AXLocalePolicy.transportRecordControl.canonical, AXLocalePolicy.transportRecordControl, true),
    ]

    static func controlBarControl(_ name: String) -> Button? {
        let matches = buttons.filter { $0.name == name }
        return matches.count == 1 ? matches[0] : nil
    }
}
