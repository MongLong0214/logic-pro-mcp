extension AccessibilityChannel {
    /// Resolve the same slot as rename_region. A mixed selection has no single
    /// inspector value, even when all selected regions happen to be audio.
    static func flexFollowTarget<Item>(
        in reading: RegionSelectionReading<Item>, track: Int, startBar: Int, currentName: String,
        requireSelected: Bool
    ) -> Item? {
        guard reading.scopeComplete, track >= 0, startBar >= 1, !currentName.isEmpty else { return nil }
        let slot = reading.regions.filter { $0.info.trackIndex == track && $0.info.startBar == startBar }
        guard slot.count == 1, let row = slot.first,
              row.info.name.utf8.elementsEqual(currentName.utf8),
              observedRegionKind(row.info) == "audio" else { return nil }
        if requireSelected && (!row.selected || reading.regions.filter({ $0.selected }).count != 1) { return nil }
        return row.item
    }

    /// AXSelected toggles. Reuse the retained-element checks for both directions
    /// and attempt the inverse even if only part of the selection changed.
    static func withFlexFollowSelection<Item, Value>(
        before: RegionSelectionReading<Item>, track: Int, startBar: Int, currentName: String,
        read: () -> RegionSelectionReading<Item>?, same: (Item, Item) -> Bool,
        selected: (Item) -> Bool?, toggle: (Item, Int, Bool) -> Void, settle: () -> Void,
        body: (Item) -> Value
    ) -> (value: Value?, selectionRestored: Bool)? {
        guard let target = flexFollowTarget(in: before, track: track, startBar: startBar,
                                            currentName: currentName, requireSelected: false) else { return nil }
        let desired = RegionSelectionReading(scopeComplete: true, regions: before.regions.map {
            (item: $0.item, info: $0.info, selected: same(target, $0.item))
        })
        func apply(_ reading: RegionSelectionReading<Item>) -> Bool {
            repairBorrowedRegions(before: reading, read: read, same: same, selected: selected,
                                  toggle: toggle, settle: settle)
        }
        var value: Value?
        if apply(desired), let fresh = read(),
           let held = flexFollowTarget(in: fresh, track: track, startBar: startBar,
                                       currentName: currentName, requireSelected: true), same(held, target) {
            value = body(held)
        }
        return (value, apply(before))
    }
}
