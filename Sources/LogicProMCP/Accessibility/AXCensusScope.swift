import ApplicationServices
import Foundation

/// A per-call scope inside which one complete Mixer census can serve several consumers that ask
/// between two boundaries.
///
/// A boundary is anything that can change what the census saw: an AX action or attribute write
/// (a press, a menu open or close, a focus change), a posted pointer or key event, and a deciding
/// read that a later proof must renew (`decided()`). The generation is process-wide on purpose: a
/// boundary reached on a thread that does not carry the task-local scope still invalidates every
/// scope, so a missed task-local can only cost a repeat, never serve a stale census.
///
/// Nothing is kept past the call: the scope object is created by the operation entry and dropped
/// with it, and a census is served only to the same held binding at the same generation.
final class AXCensusScope: @unchecked Sendable {
    @TaskLocal static var current: AXCensusScope?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var generation = 0

    static func boundary() {
        lock.lock(); generation &+= 1; lock.unlock()
    }

    /// A deciding read happened; the proof that closes it must be a fresh census.
    @discardableResult
    static func decided() -> Bool { boundary(); return true }

    private static func currentGeneration() -> Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    private struct Entry {
        let window: AXUIElement, mixer: AXUIElement, strip: AXUIElement
        let document: String
        let generation: Int
        let index: Int
    }
    private let entriesLock = NSLock()
    private var entries: [Entry] = []

    /// The index a census of this binding already gave at the current generation, if any.
    func served(window: AXUIElement, mixer: AXUIElement, strip: AXUIElement, document: String) -> Int? {
        let now = Self.currentGeneration()
        entriesLock.lock(); defer { entriesLock.unlock() }
        return entries.first {
            $0.generation == now && CFEqual($0.window, window) && CFEqual($0.mixer, mixer)
                && CFEqual($0.strip, strip) && $0.document.utf8.elementsEqual(document.utf8)
        }?.index
    }

    /// Records a census that completed. `startedAt` is the generation read before the census began,
    /// so a boundary that fell during the census leaves it unserved.
    func record(window: AXUIElement, mixer: AXUIElement, strip: AXUIElement, document: String,
                index: Int, startedAt: Int) {
        entriesLock.lock(); defer { entriesLock.unlock() }
        entries.removeAll { CFEqual($0.window, window) && CFEqual($0.mixer, mixer) && CFEqual($0.strip, strip) }
        entries.append(Entry(window: window, mixer: mixer, strip: strip, document: document,
                             generation: startedAt, index: index))
    }

    static var generationNow: Int { currentGeneration() }
}
