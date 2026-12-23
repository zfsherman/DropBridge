import Foundation
import BridgeCore

@MainActor final class TestSource: TextSource {
    var version = 0
    var reads = 0
    var sample: Sample = .unchanged
    func baseline() -> Int { version }
    func copy(_ text: String) {
        version += 1
        sample = .text(count: version, value: text)
    }
    func snapshot(ifChangedSince count: Int) -> Sample {
        reads += 1
        return count == version ? .unchanged : sample
    }
}

@MainActor final class TestStore: BindingStore {
    var saved: Binding?
    var failSave = false
    func load() -> Binding? { saved }
    func save(_ value: Binding) throws {
        if failSave { throw Problem.storage }
        saved = value
    }
    func remove() { saved = nil }
}

actor TestLink: PhoneLink {
    static let endpoint = Endpoint(host: "192.168.1.7", port: 35000)
    var writes: [String] = []
    var events: AsyncStream<PhoneEvent>.Continuation?
    var waiters: [CheckedContinuation<Void, Never>] = []
    var lifecycle: [String] = []
    private var delay = false
    private var gate: CheckedContinuation<Void, Never>?
    func delayConnection() { delay = true }
    func releaseConnection() { delay = false; gate?.resume(); gate = nil }
    var target = "phone"
    func changeTarget() { target = "other" }
    private var problem: Problem?
    func denyDiscovery() { problem = .permission }
    func discoveryProblem() async -> Problem? { problem }
    func discover() -> AsyncStream<[Candidate]> {
        if problem != nil { return AsyncStream { $0.finish() } }
        return AsyncStream {
            $0.yield([Candidate(endpoint: Self.endpoint, label: "Pixel 6", hint: "phone")])
            $0.finish()
        }
    }
    func pair(_ request: PairRequest) {}
    func connect(_ endpoint: Endpoint, expectedID: String?) async -> Session {
        lifecycle.append("connect")
        if delay { await withCheckedContinuation { gate = $0 } }
        let (stream, output) = AsyncStream<PhoneEvent>.makeStream()
        events = output
        return Session(id: UUID(), deviceID: target, label: "Pixel 6", locked: false, events: stream)
    }
    func signal(_ event: PhoneEvent) { events?.yield(event) }
    func write(_ frame: TextFrame, in session: Session) async throws -> Ack {
        writes.append(frame.text)
        await withCheckedContinuation { waiters.append($0) }
        return Ack(session: frame.session, seq: frame.seq)
    }
    func reply() { if !waiters.isEmpty { waiters.removeFirst().resume() } }
    func close(_ session: Session) { lifecycle.append("close") }
    func shutdown() { lifecycle.append("shutdown"); while !waiters.isEmpty { reply() } }
}
