import Foundation
import os

struct WirelessEnvironment: Sendable {
    var executable: @Sendable () throws -> URL = { try AdbServer.locate() }
    var launch: AdbSupervisor.Launch = AdbSupervisor.launch
    var resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL
    var directory = URL.applicationSupportDirectory.appendingPathComponent("DropBridge/Agents", isDirectory: true)
    var local: @Sendable (Endpoint) -> Bool = { $0.isLocal() }
    var browse: @Sendable () async -> BonjourBrowser.Feed = { await BonjourBrowser.scan() }
    var usb = USBEnvironment()
    var heartbeat: Duration = .seconds(3)
    var acknowledgement: Duration = .seconds(3)
}

private enum LinkRequest: Sendable {
    case wireless(Endpoint, hint: String?, code: String?)
    case usb(USBDevice)
}

public actor WirelessLink: PhoneLink {
    private let environment: WirelessEnvironment
    private var scan: Task<Void, Never>?
    private let usbQueue = DispatchQueue(label: "DropBridge.usbDiscovery", qos: .utility)
    private var usbScan: Pipe?
    private var generation = UUID()
    private var discoveryFailure: Problem?
    private var hints: [Endpoint: String] = [:]
    private var conflicts: Set<Endpoint> = []
    private var active: LinkJob?
    private var stopped = false

    public init() { environment = WirelessEnvironment() }
    init(environment: WirelessEnvironment) { self.environment = environment }

    public func discover() async -> AsyncStream<[Candidate]> {
        stopDiscovery()
        hints.removeAll()
        conflicts.removeAll()
        discoveryFailure = nil
        let (stream, output) = AsyncStream<[Candidate]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !stopped, !Task.isCancelled else { output.finish(); return stream }
        let stamp = generation
        let task = Task {
            defer { output.finish() }
            do {
                _ = try environment.executable()
                _ = try AgentResource(in: environment.resources)
                try Task.checkCancellation()
                let feed = await environment.browse()
                for try await list in feed {
                    guard !Task.isCancelled, self.generation == stamp else { return }
                    // A tap may race a removal or a new announcement for the same IP.
                    for item in list {
                        guard let hint = item.hint else { continue }
                        if let old = hints[item.endpoint], old != hint { conflicts.insert(item.endpoint) }
                        hints[item.endpoint] = hint
                    }
                    output.yield(list.filter { !conflicts.contains($0.endpoint) })
                }
            } catch {
                guard !Task.isCancelled, self.generation == stamp else { return }
                self.discoveryFailure = error as? Problem ?? .network
            }
        }
        output.onTermination = { _ in task.cancel() }
        scan = task
        return stream
    }

    public func discoveryProblem() async -> Problem? { discoveryFailure }

    public func usbDevices() async throws -> [USBDevice] {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        try? usbScan?.fileHandleForWriting.close()
        let wake = Pipe()
        usbScan = wake
        defer { if usbScan === wake { usbScan = nil } }
        let devices = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { result in
                usbQueue.async { [environment] in
                    result.resume(with: Result {
                        try environment.usb.discover(executable: environment.executable,
                                                     wake: wake.fileHandleForReading.fileDescriptor,
                                                     until: .now + .seconds(5))
                    })
                }
            }
        } onCancel: { try? wake.fileHandleForWriting.close() }
        try Task.checkCancellation()
        guard !stopped, usbScan === wake else { throw CancellationError() }
        return devices
    }

    private func stopDiscovery() {
        generation = UUID()
        scan?.cancel()
        scan = nil
    }

    public func pair(_ request: PairRequest) async throws {
        guard request.code.utf8.count == 6, request.code.utf8.allSatisfy({ (48...57).contains($0) })
        else { throw Problem.pairing }
        _ = try await open(request.endpoint, expected: nil, code: request.code)
    }

    public func connect(_ endpoint: Endpoint, expectedID: String?) async throws -> Session {
        guard let session = try await open(endpoint, expected: expectedID, code: nil) else { throw Problem.network }
        return session
    }

    public func connectUSB(_ device: USBDevice, expectedID: String?) async throws -> Session {
        guard Advertisement.validSerial(device.serial), expectedID == nil || expectedID == device.serial
        else { throw Problem.identity }
        guard device.state != .unauthorized else { throw Problem.authorization }
        guard device.state == .authorized else { throw Problem.network }
        guard let session = try await start(.usb(device), expected: expectedID) else { throw Problem.network }
        return session
    }

    private func open(_ endpoint: Endpoint, expected: String?, code: String?) async throws -> Session? {
        let hint = hints[endpoint]
        guard Endpoint(endpoint.address) == endpoint, endpoint.port != 5555, environment.local(endpoint)
        else { throw Problem.invalidAddress }
        if code == nil {
            guard !conflicts.contains(endpoint) else { throw Problem.identity }
            if let expected, let hint, expected != hint { throw Problem.identity }
        } else if hint != nil {
            throw Problem.pairing
        }
        return try await start(.wireless(endpoint, hint: hint, code: code), expected: expected)
    }

    private func start(_ request: LinkRequest, expected: String?) async throws -> Session? {
        try Task.checkCancellation()
        guard !stopped, active == nil else { throw Problem.network }
        stopDiscovery()
        let job = LinkJob()
        active = job
        do {
            let session = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    job.start(environment, request, expected, continuation)
                }
            } onCancel: { job.cancel() }
            try Task.checkCancellation()
            guard active === job, !stopped else { throw CancellationError() }
            if session == nil { await finish(job) }
            return session
        } catch {
            await finish(job)
            throw error
        }
    }

    public func write(_ frame: TextFrame, in session: Session) async throws -> Ack {
        try Task.checkCancellation()
        guard let job = active, job.id == session.id, frame.session == session.id else { throw Problem.write }
        let deadline = ContinuousClock.now + environment.acknowledgement
        let data = try WireCodec.encode(frame)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job.submit(frame.seq, data, deadline, continuation)
            }
        } onCancel: { job.cancel() }
    }

    private func finish(_ job: LinkJob) async {
        // A stale Coordinator operation may itself already be cancelled.
        job.cancel()
        await job.join()
        if active === job { active = nil }
    }

    public func close(_ session: Session) async {
        guard let job = active, job.id == session.id else { return }
        await finish(job)
    }

    public func shutdown() async {
        stopped = true
        stopDiscovery()
        try? usbScan?.fileHandleForWriting.close()
        hints.removeAll()
        conflicts.removeAll()
        if let active { await finish(active) }
        await withCheckedContinuation { done in usbQueue.async { done.resume() } }
    }
}

/// The serial queue owns all processes, including the teardown after cancellation.
/// The lock protects just the single request slot and the signal to wake poll(2).
private final class LinkJob: Sendable {
    private struct Request {
        let seq: UInt64
        let bytes: Data
        let deadline: ContinuousClock.Instant
        let reply: CheckedContinuation<Ack, Error>
    }
    private struct State {
        var closed = false
        var locked = true
        var previous: UInt64 = 0
        var pending: Request?
    }
    let id = UUID()
    private let queue = DispatchQueue(label: "DropBridge.clipboard", qos: .userInitiated)
    private let wake = Pipe()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let events = AsyncStream<PhoneEvent>.makeStream()

    private func signal() {
        var byte: UInt8 = 1
        _ = Darwin.write(wake.fileHandleForWriting.fileDescriptor, &byte, 1)
    }

    func cancel() {
        state.withLock {
            guard !$0.closed else { return }
            $0.closed = true
            signal()
        }
    }

    func join() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    func submit(_ seq: UInt64, _ bytes: Data, _ deadline: ContinuousClock.Instant,
                _ reply: CheckedContinuation<Ack, Error>) {
        let accepted = state.withLock { state in
            guard !state.closed, !state.locked, state.pending == nil, seq > state.previous else { return false }
            state.previous = seq
            state.pending = Request(seq: seq, bytes: bytes, deadline: deadline, reply: reply)
            signal()
            return true
        }
        if !accepted { reply.resume(throwing: Problem.write) }
    }

    func start(_ environment: WirelessEnvironment, _ request: LinkRequest, _ expected: String?,
               _ result: CheckedContinuation<Session?, Error>) {
        queue.async { [self] in
            var opened = false
            do {
                guard !state.withLock({ $0.closed }) else { throw CancellationError() }
                guard fcntl(wake.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
                    throw Problem.network
                }
                let resource = try AgentResource(in: environment.resources)
                let deadline = ContinuousClock.now + .seconds(21)
                let executable = try environment.executable()
                let fd = wake.fileHandleForReading.fileDescriptor
                let target: AdbTarget
                var supervisor: AdbSupervisor?
                defer { supervisor?.stop() }
                switch request {
                case .wireless(let endpoint, let hint, let code):
                    let server = try AdbServer(executable: executable, wake: fd, launch: environment.launch)
                    supervisor = server.supervisor
                    if let code {
                        let answer = try server.run(["pair", endpoint.address], input: Data((code + "\n").utf8),
                                                    until: deadline + .seconds(10), failure: .pairing)
                        guard let marker = answer.range(of: "Successfully paired to "),
                              answer[marker.upperBound...].split(whereSeparator: \.isWhitespace).first == Substring(endpoint.address)
                        else { throw Problem.pairing }
                        result.resume(returning: nil)
                        return
                    }
                    target = try AdbTarget(server: server, endpoint: endpoint, expected: expected,
                                           hint: hint, until: deadline)
                case .usb(let device):
                    let usb = try USBTransport(environment: environment.usb, serial: device.serial, executable: executable,
                                               wake: fd, until: deadline)
                    target = try AdbTarget(usb: usb, executable: executable, wake: fd, expected: expected, until: deadline)
                }
                let registration = try AgentRegistration(directory: environment.directory, serial: target.serial)
                defer { try? target.cleanup(registration, until: .now + .seconds(2)) }
                let agent = try target.launch(resource, registration: registration, until: deadline)
                defer { agent.stop() }
                do {
                    try communicate(agent, deadline: deadline, heartbeat: environment.heartbeat) { locked in
                        opened = true
                        result.resume(returning: Session(id: id, deviceID: target.serial, label: target.model,
                                                        locked: locked, events: events.stream,
                                                        supportsWireless: target.supportsWireless))
                    }
                } catch {
                    // Report a lost ACK or heartbeat before the bounded remote cleanup.
                    disconnect(error)
                    throw error
                }
            } catch {
                if !opened { result.resume(throwing: error) }
            }
        }
    }

    private func disconnect(_ error: Error) {
        let problem = error as? Problem ?? .network
        let pending = state.withLock { state in
            state.closed = true
            defer { state.pending = nil }
            return state.pending
        }
        pending?.reply.resume(throwing: problem)
        events.continuation.yield(.disconnected(problem))
        events.continuation.finish()
    }

    private func communicate(_ agent: AdbProcess, deadline: ContinuousClock.Instant, heartbeat: Duration,
                             ready: (Bool) -> Void) throws -> Never {
        var parser = WireCodec()
        var receivedReady = false
        var locked: Bool?
        var nextState = min(deadline, .now + heartbeat)
        var inFlight: Request?
        while true {
            let request = try state.withLock { state -> Request? in
                guard !state.closed else { throw CancellationError() }
                // submit may have raced the previous read. Do not mistake its own
                // wake byte for a cancellation during the nonblocking send.
                if state.pending != nil {
                    var byte: UInt8 = 0
                    _ = Darwin.read(wake.fileHandleForReading.fileDescriptor, &byte, 1)
                }
                return state.pending
            }
            if let request, inFlight == nil {
                guard locked == false else { throw Problem.write }
                try agent.send(request.bytes, until: min(nextState, request.deadline))
                inFlight = request
            }
            let limit = min(nextState, inFlight?.deadline ?? nextState)
            guard let data = try agent.read(until: limit) else { continue }
            guard !data.isEmpty else { throw Problem.network }
            for message in try parser.receive(data) {
                guard ContinuousClock.now < nextState else { throw Problem.timeout }
                switch message {
                case .ready:
                    guard !receivedReady else { throw Problem.incompatible }
                    receivedReady = true
                case .state(let value):
                    guard receivedReady else { throw Problem.incompatible }
                    nextState = .now + heartbeat
                    let pending = state.withLock {
                        $0.locked = value
                        return $0.pending != nil
                    }
                    if locked == nil { ready(value) }
                    else if locked != value { events.continuation.yield(.locked(value)) }
                    locked = value
                    if value && pending { throw Problem.write }
                case .ack(let session, let seq, let status):
                    guard let sent = inFlight, session == id, seq == sent.seq, status == .ok,
                          locked == false else { throw Problem.write }
                    guard ContinuousClock.now < sent.deadline else { throw Problem.timeout }
                    try state.withLock {
                        guard !$0.closed else { throw CancellationError() }
                        $0.pending = nil
                    }
                    inFlight = nil
                    sent.reply.resume(returning: Ack(session: id, seq: seq))
                }
            }
        }
    }
}
