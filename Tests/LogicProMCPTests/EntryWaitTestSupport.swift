import Testing

struct EndedBeforeEntry: Error {}

/// Waits until `work` stands at the point `entry` waits for. A command that is refused never gets there: the test then
/// fails with the command's answer, one second after it ended, instead of waiting for ever.
func waitForEntry<T: Sendable, F: Error>(
    of work: Task<T, F>, sourceLocation: SourceLocation = #_sourceLocation, _ entry: @escaping @Sendable () async -> Void
) async throws {
    let (first, reached) = AsyncStream<Result<T, F>?>.makeStream()
    Task { await entry(); reached.yield(nil) }
    Task {
        let answer = await work.result
        try? await Task.sleep(for: .seconds(1))
        reached.yield(answer)
    }
    var events = first.makeAsyncIterator()
    if let ended = await events.next(), let answer = ended {
        Issue.record("The command ended before the point this test waits for. Its answer: \(answer)", sourceLocation: sourceLocation)
        throw EndedBeforeEntry()
    }
}

@Suite struct EntryWaitTests {
    @Test("a command that ends before the point a test waits for fails that test with its answer")
    func refusedCommand() async {
        await withKnownIssue {
            try await waitForEntry(of: Task { "refused" }) { await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in } }
        }
    }

    @Test("a command that stands at the point is waited for, also when it has ended by then")
    func reachedPoint() async throws {
        let (open, gate) = AsyncStream<Void>.makeStream()
        let work = Task { for await _ in open { break } }
        try await waitForEntry(of: work) {}
        gate.yield()
        await work.value
        try await waitForEntry(of: work) {}
    }
}
