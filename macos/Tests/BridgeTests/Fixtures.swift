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
    var waiters: [CheckedContinuation<Reply, Never>] = []
    var lifecycle: [String] = []
    private var delay = false
    private var gate: CheckedContinuation<Void, Never>?
    func delayConnection() { delay = true }
    func releaseConnection() { delay = false; gate?.resume(); gate = nil }
    var target = "phone"
    func changeTarget() { target = "other" }
    private var advertised = TestLink.endpoint
    func rotatePort() { advertised = Endpoint(host: Self.endpoint.host, port: Self.endpoint.port + 1) }
    private(set) var endpoints: [Endpoint] = []
    private var problem: Problem?
    func denyDiscovery() { problem = .permission }
    func discoveryProblem() async -> Problem? { problem }
    func discover() -> AsyncStream<[Candidate]> {
        if problem != nil { return AsyncStream { $0.finish() } }
        return AsyncStream {
            $0.yield([Candidate(endpoint: advertised, label: "Pixel 6", hint: "phone")])
            $0.finish()
        }
    }
    func pair(_ request: PairRequest) {}
    func connect(_ endpoint: Endpoint, expectedID: String?) async -> Session {
        lifecycle.append("connect")
        endpoints.append(endpoint)
        if delay { await withCheckedContinuation { gate = $0 } }
        let (stream, output) = AsyncStream<PhoneEvent>.makeStream()
        events = output
        return Session(id: UUID(), deviceID: target, label: "Pixel 6", locked: false, events: stream)
    }
    func signal(_ event: PhoneEvent) { events?.yield(event) }
    enum Reply {
        case accepted, timeout, wrongSession, wrongSequence
    }
    func write(_ frame: TextFrame, in session: Session) async throws -> Ack {
        writes.append(frame.text)
        let result = await withCheckedContinuation { waiters.append($0) }
        switch result {
        case .accepted: return Ack(session: frame.session, seq: frame.seq)
        case .timeout: throw Problem.timeout
        case .wrongSession: return Ack(session: UUID(), seq: frame.seq)
        case .wrongSequence: return Ack(session: frame.session, seq: frame.seq + 1)
        }
    }
    func reply(_ result: Reply = .accepted) {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume(returning: result)
    }
    func close(_ session: Session) { lifecycle.append("close") }
    func shutdown() { lifecycle.append("shutdown"); while !waiters.isEmpty { reply() } }
}
