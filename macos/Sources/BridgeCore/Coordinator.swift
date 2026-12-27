import Foundation
import Observation

/// Owns the bindings and every transition that can grant access to the pasteboard.
/// Transport callbacks may outlive their connection, so each is scoped to a generation.
@MainActor @Observable public final class Coordinator: SyncControl {
    public private(set) var state: LinkState = .unbound
    public private(set) var bindings: [Binding] = []
    public private(set) var activeDeviceID: String?
    public var binding: Binding? { bindings.first { $0.deviceID == activeDeviceID } }
    /// The active device is suspended while a new one is discovered and confirmed.
    public private(set) var addingDevice = false
    public var connectionMode: ConnectionMode { binding?.effectiveMode ?? .automatic }
    public private(set) var channel: SyncChannel?
    public private(set) var usbDevices: [USBDevice] = []
    public private(set) var usbProblem: Problem?
    public private(set) var candidates: [Candidate] = []
    public private(set) var proposed: Binding?
    public private(set) var delivery: Delivery = .waiting
    public private(set) var retryIn: Int?
    public private(set) var clipboardDenied = false

    private let link: any PhoneLink
    private let source: any TextSource
    private let store: any BindingStore
    private let automaticTimers: Bool
    private let usbScanInterval: Duration
    private enum USBRetry {
        case ready, after(ContinuousClock.Instant), onReattachment(Problem)

        var canConnect: Bool {
            switch self {
            case .ready: true
            case .after(let time): .now >= time
            case .onReattachment: false
            }
        }
    }
    /// The device this connection must belong to. Adding a device behaves as if
    /// nothing were bound, so the suspended device's consent, identity and mode
    /// can never apply to an unconfirmed phone.
    private var target: Binding? { addingDevice ? nil : binding }
    private var targetMode: ConnectionMode { target?.effectiveMode ?? .automatic }
    private var channelAllowed: Bool {
        switch targetMode {
        case .automatic: true
        case .usb: channel == .usb
        case .wifi: channel == .wifi
        }
    }
    private var usbRetry: USBRetry = .ready
    private var session: Session?
    // Readable by tests, which wait for work to finish instead of for time to pass.
    private(set) var locked = false
    private var changeCount = 0
    private var generation = UUID()
    private var seq: UInt64 = 0
    private var pending: TextFrame?
    private var failures = 0
    private var lastEndpoint: Endpoint?
    private var sleeping = false
    private var terminating = false

    @ObservationIgnored private(set) var operation: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var sender: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private(set) var usbObserver: Task<Void, Never>?
    @ObservationIgnored private(set) var usbRefresh: Task<Void, Never>?

    public init(link: any PhoneLink, source: any TextSource, store: any BindingStore,
                automaticTimers: Bool = true, usbScanInterval: Duration = .seconds(2)) {
        self.link = link
        self.source = source
        self.store = store
        self.automaticTimers = automaticTimers
        self.usbScanInterval = usbScanInterval
    }

    public func launch() {
        addingDevice = false
        do {
            let set = try store.loadAll()
            bindings = set.devices
            activeDeviceID = set.activeDeviceID
        } catch {
            reset()
            bindings = []
            activeDeviceID = nil
            state = .blocked(.storage)
            return
        }
        retry()
    }

    public func retry() {
        guard !sleeping, !terminating else { return }
        if addingDevice {
            // Retry the new device only. The suspended one resumes on cancel.
            switch channel {
            case .usb: searchUSB()
            case .wifi: searchWireless()
            case nil: reset(); state = .unbound
            }
            return
        }
        guard let binding else { reset(); state = .unbound; return }
        guard binding.autoSync else { reset(); state = .disabled; return }
        usbRetry = .ready
        search()
    }

    public func search() {
        guard !sleeping, !terminating, target?.autoSync != false else { return }
        if target != nil && targetMode != .wifi {
            searchUSB()
        } else {
            searchWireless()
        }
    }

    public func searchUSB() {
        guard !sleeping, !terminating, target?.autoSync != false, targetMode != .wifi else { return }
        reset()
        channel = .usb
        state = .searching
        observeUSB()
    }

    private func searchWireless() {
        reset()
        channel = .wifi
        state = .searching
        observeCandidates()
        observeUSB()
        schedule(seconds: 8) { model in
            if model.target != nil || model.candidates.isEmpty { model.fail(.notFound) }
        }
    }

    /// Inspect USB first on launch. While using Wi-Fi, keep watching for the
    /// bound phone. A connected USB session already has disconnects and a heartbeat.
    private func observeUSB() {
        let initialScan = channel == .usb && state == .searching
        guard initialScan || (channel == .wifi && target?.autoSync == true && targetMode == .automatic),
              usbObserver == nil, !sleeping, !terminating, !clipboardDenied,
              state != .blocked(.storage), state != .blocked(.missingAgent) else { return }
        let stamp = generation
        usbObserver = Task { [weak self, link, usbScanInterval] in
            if !initialScan {
                do { try await Task.sleep(for: usbScanInterval) } catch { return }
            }
            while !Task.isCancelled {
                let devices: [USBDevice]
                let issue: Problem?
                do {
                    devices = try await link.usbDevices()
                    issue = nil
                } catch {
                    devices = []
                    issue = error as? Problem ?? .network
                }
                guard !Task.isCancelled, self?.generation == stamp else { return }
                self?.updateUSB(devices, issue: issue)
                do { try await Task.sleep(for: usbScanInterval) } catch { return }
            }
        }
    }

    private func updateUSB(_ list: [USBDevice], issue: Problem?) {
        if usbDevices != list { usbDevices = list }
        guard let target, target.autoSync else {
            if usbProblem != issue { usbProblem = issue }
            return
        }
        let matches = list.filter { $0.serial == target.deviceID }
        if issue == nil && !matches.contains(where: { $0.state == .authorized }) { usbRetry = .ready }
        let problem: Problem?
        if case .onReattachment(let failure) = usbRetry { problem = failure }
        else { problem = issue }
        if usbProblem != problem { usbProblem = problem }
        if matches.count == 1, let device = matches.first, device.state == .authorized,
           sender == nil, pending == nil, usbRetry.canConnect {
            chooseUSB(device)
        } else if channel == .usb && targetMode == .automatic {
            searchWireless()
        }
    }

    /// One passive scan for an open panel. It only reports what is plugged in, so
    /// it stays allowed while paused or on Wi-Fi only, where nothing polls USB.
    public func refreshUSBDevices() {
        guard !sleeping, !terminating, !addingDevice, binding != nil, usbObserver == nil,
              state != .blocked(.storage), state != .blocked(.missingAgent) else { return }
        usbRefresh?.cancel()
        let stamp = generation
        usbRefresh = Task { [weak self, link] in
            guard let devices = try? await link.usbDevices(), !Task.isCancelled,
                  let self, self.generation == stamp, self.usbObserver == nil else { return }
            if self.usbDevices != devices { self.usbDevices = devices }
        }
    }

    public func chooseUSB(_ device: USBDevice) {
        guard !terminating, !sleeping, target?.autoSync != false, targetMode != .wifi,
              !device.serial.isEmpty, device.state == .authorized,
              usbDevices.filter({ $0.serial == device.serial }) == [device],
              target == nil || target?.deviceID == device.serial else { return }
        connect(channel: .usb, expected: device.serial) { link in
            try await link.connectUSB(device, expectedID: device.serial)
        }
    }

    /// Listen during backoff too. A newly advertised port can be tried immediately,
    /// while a cached announcement for the failed connection must respect the delay.
    private func observeCandidates() {
        let stamp = generation
        let priorClose = closing
        operation = Task { [weak self, link] in
            await priorClose?.value
            guard !Task.isCancelled else { return }
            let stream = await link.discover()
            for await list in stream {
                guard let self, self.generation == stamp else { return }
                if self.state == .searching { self.candidates = list }
                guard let id = self.target?.deviceID else { continue }
                let matches = list.filter { $0.hint == id }
                guard let item = matches.first else { continue }
                // Multiple interfaces advertising one serial must not alternate
                // between failed addresses in a tight reconnect loop.
                if self.state == .interrupted,
                   matches.count != 1 || item.endpoint == self.lastEndpoint { continue }
                self.choose(item.endpoint)
                return
            }
            guard !Task.isCancelled, let issue = await link.discoveryProblem(),
                  let self, self.generation == stamp else { return }
            if self.state == .interrupted && Self.canRetry(issue) { return }
            self.fail(issue)
        }
    }

    /// Manual endpoint or deliberate selection. The authenticated identity is checked again.
    public func choose(_ endpoint: Endpoint) {
        guard !terminating, !sleeping, target?.autoSync != false, targetMode != .usb else { return }
        let expected = target?.deviceID
        connect(channel: .wifi, expected: expected) { link in
            try await link.connect(endpoint, expectedID: expected)
        }
        lastEndpoint = endpoint
    }

    private func connect(channel: SyncChannel, expected: String?,
                         open: @escaping @Sendable (any PhoneLink) async throws -> Session) {
        reset()
        self.channel = channel
        state = .connecting
        let stamp = generation, priorClose = closing
        operation = Task { [weak self, link] in
            await priorClose?.value
            guard !Task.isCancelled else { return }
            do {
                let connected = try await open(link)
                guard let self, self.generation == stamp else {
                    await link.close(connected)
                    return
                }
                self.accept(connected, expected: expected)
            } catch {
                guard let self, self.generation == stamp else { return }
                self.fail(error as? Problem ?? .network)
            }
        }
        observeUSB()
        schedule(seconds: 25) { $0.fail(.timeout) }
    }

    public func pair(_ request: PairRequest) {
        guard !terminating, !sleeping, target?.autoSync != false, targetMode != .usb else { return }
        reset()
        channel = .wifi
        state = .connecting
        let stamp = generation, priorClose = closing
        operation = Task { [weak self, link] in
            await priorClose?.value
            guard !Task.isCancelled else { return }
            do {
                try await link.pair(request)
                guard let self, self.generation == stamp else { return }
                self.search()
            } catch {
                guard let self, self.generation == stamp else { return }
                self.fail(error as? Problem ?? .pairing)
            }
        }
        schedule(seconds: 35) { $0.fail(.pairing) }
    }

    /// Closes the old session before anything else, then honors the target's own
    /// remembered preference. Text copied before the switch is never replayed.
    public func switchDevice(to deviceID: String) {
        guard !terminating, bindings.contains(where: { $0.deviceID == deviceID }),
              deviceID != activeDeviceID || addingDevice else { return }
        leaveDevice()
        guard saveSet(BindingSet(activeDeviceID: deviceID, devices: bindings)) else { return }
        resumeActiveDevice()
    }

    public func beginAddingDevice(via channel: SyncChannel? = nil) {
        guard !terminating, !sleeping else { return }
        leaveDevice()
        addingDevice = true
        switch channel {
        case .usb: searchUSB()
        case .wifi: searchWireless()
        case nil: state = .unbound
        }
    }

    /// Verify a newly discovered phone directly. It still needs confirmation.
    public func beginBindingUSB(_ device: USBDevice) {
        guard !terminating, !sleeping, !device.serial.isEmpty, device.state == .authorized,
              !bindings.contains(where: { $0.deviceID == device.serial }),
              usbDevices.filter({ $0.serial == device.serial }) == [device] else { return }
        leaveDevice()
        addingDevice = true
        connect(channel: .usb, expected: device.serial) { link in
            try await link.connectUSB(device, expectedID: device.serial)
        }
    }

    public func cancelAddingDevice() {
        guard addingDevice, !terminating else { return }
        leaveDevice()
        resumeActiveDevice()
    }

    /// Backoff and USB failures belong to one device and must not affect the next.
    private func leaveDevice() {
        reset()
        addingDevice = false
        usbRetry = .ready
        failures = 0
    }

    private func resumeActiveDevice() {
        if binding == nil { state = .unbound }
        else if sleeping { state = .asleep }
        else { retry() }
    }

    public func cancel() {
        if addingDevice { cancelAddingDevice(); return }
        reset()
        if binding != nil { setAutoSync(false) }
        else { state = .unbound }
    }

    private func accept(_ connected: Session, expected: String?) {
        timer?.cancel()
        session = connected
        guard !connected.deviceID.isEmpty, !connected.label.isEmpty,
              expected == nil || expected == connected.deviceID else {
            fail(.identity)
            return
        }
        locked = connected.locked
        let stamp = generation
        monitor = Task { [weak self] in
            for await event in connected.events {
                guard let self, self.generation == stamp else { return }
                switch event {
                case .disconnected(let problem): self.fail(problem); return
                case .locked(let value): self.lockChanged(value)
                }
            }
            guard let self, self.generation == stamp else { return }
            self.fail(.network)
        }
        guard let current = target else {
            let known = bindings.first { $0.deviceID == connected.deviceID }
            // Binding locks the mode to USB when the phone has no wireless debugging.
            proposed = Binding(deviceID: connected.deviceID, label: connected.label, autoSync: false,
                               mode: known?.mode ?? .automatic,
                               supportsWireless: connected.supportsWireless)
            state = .confirming
            return
        }
        if current.label != connected.label || current.supportsWireless != connected.supportsWireless {
            let updated = Binding(deviceID: current.deviceID, label: connected.label,
                                  autoSync: current.autoSync, mode: current.mode,
                                  supportsWireless: connected.supportsWireless)
            guard save(updated) else { return }
        }
        beginReading()
    }

    public func confirm(autoSync: Bool) {
        guard state == .confirming, let proposed, session?.deviceID == proposed.deviceID else { return }
        var confirmed = proposed
        confirmed.autoSync = autoSync
        if !autoSync { reset() }
        var devices = bindings
        if let index = devices.firstIndex(where: { $0.deviceID == confirmed.deviceID }) {
            devices[index] = confirmed
        } else {
            devices.append(confirmed)
        }
        guard saveSet(BindingSet(activeDeviceID: confirmed.deviceID, devices: devices)) else { return }
        self.proposed = nil
        addingDevice = false
        usbRetry = .ready
        failures = 0
        if autoSync { beginReading() }
        else { state = .disabled }
    }

    public func setAutoSync(_ enabled: Bool) {
        guard var value = binding, !terminating else { return }
        value.autoSync = enabled
        // The open session belongs to an unconfirmed phone. Only remember the
        // suspended device's preference; it applies when that device resumes.
        if addingDevice { _ = save(value); return }
        if !enabled { reset() }
        guard save(value) else { return }
        if !enabled { state = .disabled }
        else if session == nil { retry() }
    }

    public func setConnectionMode(_ mode: ConnectionMode) {
        guard var value = binding, !addingDevice, mode != value.mode, !terminating,
              value.supportsWireless || mode == .usb else { return }
        value.mode = mode
        guard save(value), value.autoSync, !sleeping, !clipboardDenied else { return }
        if session != nil && channelAllowed {
            stopObservingUSB()
            usbRetry = .ready
            observeUSB()
            return
        }
        retry()
    }

    /// Replace one bound device without changing which one is active.
    private func save(_ value: Binding) -> Bool {
        saveSet(BindingSet(activeDeviceID: activeDeviceID,
                           devices: bindings.map { $0.deviceID == value.deviceID ? value : $0 }))
    }

    private func saveSet(_ set: BindingSet) -> Bool {
        do {
            try store.saveAll(set)
            bindings = set.devices
            activeDeviceID = set.activeDeviceID
            return true
        } catch {
            reset()
            try? store.removeAll()
            bindings = []
            activeDeviceID = nil
            addingDevice = false
            state = .blocked(.storage)
            return false
        }
    }

    /// Forget the active device, or clear an unreadable record when there is none.
    public func forget() {
        if let activeDeviceID { forget(deviceID: activeDeviceID); return }
        leaveDevice()
        bindings = []
        do { try store.removeAll(); state = .unbound }
        catch { state = .blocked(.storage) }
    }

    public func forget(deviceID: String) {
        guard !terminating, bindings.contains(where: { $0.deviceID == deviceID }) else { return }
        let remaining = bindings.filter { $0.deviceID != deviceID }
        guard deviceID == activeDeviceID else {
            _ = saveSet(BindingSet(activeDeviceID: activeDeviceID, devices: remaining))
            return
        }
        let next = nextDeviceAfterForgetting(deviceID)
        leaveDevice()
        guard saveSet(BindingSet(activeDeviceID: next?.deviceID, devices: remaining)) else { return }
        resumeActiveDevice()
    }

    /// The device that takes over if this one is forgotten: the next in the list,
    /// or the previous one after the last. Nil when it's the only device, or isn't
    /// active and so needs no replacement.
    public func nextDeviceAfterForgetting(_ deviceID: String) -> Binding? {
        guard deviceID == activeDeviceID,
              let index = bindings.firstIndex(where: { $0.deviceID == deviceID }) else { return nil }
        var remaining = bindings
        remaining.remove(at: index)
        return remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
    }

    public func sleep() {
        sleeping = true
        // A blocked session is already stopped. Preserve the permission prompt
        // the user needs to resolve across sleep and wake.
        if case .blocked = state {
            stopObservingUSB()
            return
        }
        reset()
        state = .asleep
    }

    public func wake() {
        guard sleeping else { return }
        sleeping = false
        if case .blocked = state { observeUSB(); return }
        retry()
    }

    public func quit() async {
        terminating = true
        reset()
        state = .disabled
        await closing?.value
        await link.shutdown()
    }

    private func lockChanged(_ value: Bool) {
        guard value != locked else { return }
        locked = value
        guard target?.autoSync == true else { return }
        // Close rather than keep a potentially pending write across the lock boundary.
        if value && sender != nil { fail(.network); return }
        if value { stopReading(); state = .locked }
        else { beginReading() }
    }

    private func beginReading() {
        guard !terminating, !sleeping, let target, target.autoSync,
              session?.deviceID == target.deviceID else { return }
        // A known phone can be verified over a channel its saved mode excludes.
        // Reconnect over the permitted one, and never read for this session.
        guard channelAllowed else { retry(); return }
        failures = 0
        observeUSB()
        if locked { state = .locked; return }
        changeCount = source.baseline()
        delivery = .waiting
        state = .ready
        guard automaticTimers else { return }
        reader?.cancel()
        reader = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self else { return }
                self.poll()
            }
        }
    }

    func poll() {
        guard state == .ready, let session else { return }
        let stamp = generation
        let sample = source.snapshot(ifChangedSince: changeCount)
        guard stamp == generation, state == .ready else { return }
        if sample == .unchanged { return }
        pending = nil
        seq &+= 1
        switch sample {
        case .unchanged: return
        case .changedDuringRead: delivery = .waiting
        case .skipped(let count, let reason):
            changeCount = count
            delivery = .skipped(reason)
        case .denied: fail(.permission, readingClipboard: true)
        case .text(let count, let value):
            changeCount = count
            guard !value.isEmpty else { delivery = .skipped(.empty); return }
            guard value.utf8.count <= 65536 else { delivery = .skipped(.tooLarge); return }
            pending = TextFrame(session: session.id, seq: seq, text: value)
            delivery = .sending
            flush()
        }
    }

    private func flush() {
        guard state == .ready, let session, sender == nil, let frame = pending else { return }
        pending = nil
        guard source.baseline() == changeCount else { delivery = .waiting; return }
        let stamp = generation
        let version = changeCount
        sender = Task { [weak self, link] in
            guard !Task.isCancelled, self?.generation == stamp else { return }
            guard self?.seq == frame.seq, self?.source.baseline() == version else {
                self?.sender = nil
                if self?.seq == frame.seq { self?.delivery = .waiting }
                self?.flush()
                return
            }
            do {
                let ack = try await link.write(frame, in: session)
                guard let self, self.generation == stamp else { return }
                guard ack.seq == frame.seq, ack.session == frame.session else { self.fail(.write); return }
                self.sender = nil
                if self.seq == frame.seq { self.delivery = .sent(Date()) }
                self.flush()
            } catch {
                guard let self, self.generation == stamp else { return }
                self.fail(error as? Problem ?? .write)
            }
        }
    }

    private static func canRetry(_ problem: Problem) -> Bool {
        [.notFound, .timeout, .network, .write].contains(problem)
    }

    private func fail(_ problem: Problem, readingClipboard: Bool = false) {
        let uncertain = sender != nil
        let failedEndpoint = lastEndpoint
        let failedChannel = channel
        if failedChannel == .usb, target?.autoSync == true, targetMode == .automatic,
           !readingClipboard, problem != .missingAgent, problem != .storage {
            // Avoid repeatedly tearing down healthy Wi-Fi for an incompatible
            // USB transport. Removal, a new authorization or manual retry resets it.
            if !Self.canRetry(problem) { usbRetry = .onReattachment(problem) }
            else if session == nil { usbRetry = .after(.now + .seconds(30)) }
            else { usbRetry = .ready }
            searchWireless()
            if uncertain { delivery = .unknown }
            return
        }
        reset()
        channel = failedChannel
        clipboardDenied = readingClipboard
        if uncertain { delivery = .unknown }
        guard target?.autoSync == true, Self.canRetry(problem) else {
            state = .blocked(problem)
            observeUSB()
            return
        }
        state = .interrupted
        lastEndpoint = failedEndpoint
        let delay = [2, 5, 15, 30][min(failures, 3)]
        failures += 1
        retryIn = delay
        if failedChannel == .wifi {
            observeCandidates()
            observeUSB()
        }
        schedule(seconds: delay) { $0.search() }
    }

    private func schedule(seconds: Int, action: @escaping @MainActor (Coordinator) -> Void) {
        guard automaticTimers else { return }
        let stamp = generation
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.generation == stamp else { return }
            action(self)
        }
    }

    private func stopReading() {
        reader?.cancel()
        reader = nil
        sender?.cancel()
        sender = nil
        pending = nil
        delivery = .waiting
    }

    private func stopObservingUSB() {
        usbObserver?.cancel()
        usbObserver = nil
        usbRefresh?.cancel()
        usbRefresh = nil
        usbDevices = []
        usbProblem = nil
    }

    private func reset() {
        generation = UUID()
        stopObservingUSB()
        channel = nil
        clipboardDenied = false
        stopReading()
        timer?.cancel()
        monitor?.cancel()
        let previous = operation
        previous?.cancel()
        operation = nil
        retryIn = nil
        lastEndpoint = nil
        proposed = nil
        candidates = []
        let old = session
        if old != nil || previous != nil {
            let prior = closing
            closing = Task { [link] in
                await prior?.value
                await previous?.value
                if let old { await link.close(old) }
            }
        }
        session = nil
    }
}
