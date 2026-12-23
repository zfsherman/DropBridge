import Foundation
import Testing
@testable import BridgeCore

private actor SwitchLink: PhoneLink {
    private var devices: [USBDevice] = []
    private var usbFailure: Problem?
    private var discoveryDenied = false
    private var returnOnWirelessConnect: USBDevice?
    private var wirelessOutOfRange = false
    private var reportedSerial: String?
    private var events: [UUID: AsyncStream<PhoneEvent>.Continuation] = [:]
    private var heldWrite: CheckedContinuation<Void, Never>?
    private var holdNext = false
    private(set) var scans = 0
    private(set) var discoveries = 0
    private(set) var attempts: [SyncChannel] = []
    private(set) var usbTargets: [String] = []
    private(set) var expectedIDs: [String?] = []
    private(set) var writes: [String] = []

    func attach(_ list: [USBDevice], failure: Problem? = nil) {
        devices = list
        usbFailure = failure
    }

    func unplug(reattachOnWiFi device: USBDevice? = nil) {
        devices = []
        returnOnWirelessConnect = device
        for output in events.values { output.yield(.disconnected(.network)) }
    }

    func reattachBeforeNextScan() {
        // The shell disconnected, but by the time discovery runs the phone
        // is already listed again and Wi-Fi hasn't advertised an endpoint.
        wirelessOutOfRange = true
        for output in events.values { output.yield(.disconnected(.network)) }
    }

    func denyDiscovery() { discoveryDenied = true }
    func discoveryProblem() async -> Problem? { discoveryDenied ? .permission : nil }
    func changeIdentity(to serial: String) { reportedSerial = serial }

    func lock(_ locked: Bool) {
        for output in events.values { output.yield(.locked(locked)) }
    }

    func usbDevices() -> [USBDevice] {
        scans += 1
        return devices
    }

    func discover() -> AsyncStream<[Candidate]> {
        discoveries += 1
        if discoveryDenied || wirelessOutOfRange { return AsyncStream { $0.finish() } }
        return AsyncStream {
            $0.yield([Candidate(endpoint: TestLink.endpoint, label: "Pixel 6", hint: "phone")])
            $0.finish()
        }
    }

    func pair(_ request: PairRequest) {}

    func connect(_ endpoint: Endpoint, expectedID: String?) -> Session {
        attempts.append(.wifi)
        expectedIDs.append(expectedID)
        if let device = returnOnWirelessConnect {
            returnOnWirelessConnect = nil
            devices = [device]
        }
        return open("phone")
    }

    func connectUSB(_ device: USBDevice, expectedID: String?) throws -> Session {
        attempts.append(.usb)
        expectedIDs.append(expectedID)
        usbTargets.append(device.serial)
        if let usbFailure { throw usbFailure }
        return open(reportedSerial ?? device.serial)
    }

    private func open(_ serial: String) -> Session {
        #expect(events.isEmpty, "Close the previous session before establishing another")
        let id = UUID()
        let (stream, output) = AsyncStream<PhoneEvent>.makeStream()
        events[id] = output
        return Session(id: id, deviceID: serial, label: "Pixel 6", locked: false, events: stream)
    }

    func holdNextWrite() { holdNext = true }

    func acknowledge() {
        heldWrite?.resume()
        heldWrite = nil
    }

    func write(_ frame: TextFrame, in session: Session) async -> Ack {
        #expect(events[session.id] != nil)
        writes.append(frame.text)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { heldWrite = $0 }
        }
        return Ack(session: frame.session, seq: frame.seq)
    }

    func close(_ session: Session) {
        events.removeValue(forKey: session.id)?.finish()
        acknowledge()
    }

    func shutdown() { #expect(events.isEmpty) }
}

@MainActor
struct ChannelSwitchTests {
    private let source = TestSource()
    private let store = TestStore()
    private let link = SwitchLink()
    private let phone = USBDevice(serial: "phone", label: "Pixel 6", state: .authorized)

    private func model() -> Coordinator {
        Coordinator(link: link, source: source, store: store,
                    automaticTimers: false, usbScanInterval: .milliseconds(15))
    }

    private func bound(_ mode: ConnectionMode = .automatic) -> Coordinator {
        store.saved = Binding(deviceID: phone.serial, label: phone.label, autoSync: true, mode: mode)
        let m = model()
        m.launch()
        return m
    }

    private func until(_ condition: () async -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await condition()) {
            guard ContinuousClock.now < limit else { throw Problem.timeout }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func oldBindingsDefaultToAutomaticWithoutEnablingSync() throws {
        let data = Data(#"{"deviceID":"phone","label":"Pixel 6","autoSync":false}"#.utf8)
        var value = try JSONDecoder().decode(Binding.self, from: data)
        #expect(value.mode == .automatic)
        #expect(!value.autoSync)
        value.mode = .usb
        let encoded = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(Binding.self, from: encoded) == value)
    }

    @Test func firstUSBConnectionRequiresSelectionAndConfirmation() async throws {
        let m = model()
        await link.attach([phone, phone])
        m.launch()
        m.searchUSB()
        try await until { m.usbDevices.count == 2 }
        m.chooseUSB(phone)
        #expect(m.state == .searching)
        await link.attach([phone])
        try await until { m.usbDevices == [phone] }
        #expect(m.channel == .usb)
        #expect(await link.attempts.isEmpty)
        m.poll()
        m.chooseUSB(phone)
        try await until { m.state == .confirming }
        source.copy("before consent")
        m.poll()
        #expect(source.reads == 0)
        #expect(store.saved == nil)
        #expect(await link.expectedIDs == [phone.serial])
        m.confirm(autoSync: true)
        #expect(store.saved?.deviceID == phone.serial)
        #expect(m.state == .ready)
        m.poll()
        #expect(m.delivery == .waiting)
        await m.quit()
    }

    @Test func hotPlugOnlyFollowsBoundDeviceAndDropsPendingCopies() async throws {
        let other = USBDevice(serial: "other", label: phone.label, state: .authorized)
        await link.attach([other])
        let m = bound()
        try await until { m.state == .ready && m.channel == .wifi }
        await link.holdNextWrite()
        source.copy("wireless")
        m.poll()
        try await until { await link.writes == ["wireless"] }
        let scans = await link.scans
        await link.attach([other, phone])
        try await until { await link.scans >= scans + 2 }
        #expect(m.channel == .wifi)
        await link.acknowledge()
        try await until { m.state == .ready && m.channel == .usb }
        m.poll()
        #expect(m.delivery == .waiting)
        await link.holdNextWrite()
        source.copy("wired")
        m.poll()
        try await until { await link.writes == ["wireless", "wired"] }
        source.copy("queued on old session")
        m.poll()
        await link.unplug()
        try await until { m.state == .ready && m.channel == .wifi }
        m.poll()
        #expect(m.delivery == .waiting)
        #expect(await link.attempts == [.wifi, .usb, .wifi])
        #expect(await link.usbTargets == [phone.serial])
        #expect(await link.expectedIDs == ["phone", "phone", "phone"])
        #expect(await link.writes == ["wireless", "wired"])
        await m.quit()
    }

    @Test func automaticPrefersUSBOnLaunchAndWakeAndStopsReadingWhenDisabled() async throws {
        await link.attach([phone])
        let m = bound()
        try await until { m.state == .ready && m.channel == .usb }
        m.sleep()
        source.copy("asleep")
        m.poll()
        m.wake()
        try await until { m.state == .ready && m.channel == .usb }
        #expect(await link.attempts == [.usb, .usb])
        m.setAutoSync(false)
        m.poll()
        m.forget()
        m.poll()
        await m.quit()
        m.poll()
        #expect(source.reads == 0)
        #expect(store.saved == nil)
    }

    @Test func failedUSBConnectFallsBackWithoutLooping() async throws {
        await link.attach([phone], failure: .network)
        let m = bound()
        try await until { m.state == .ready && m.channel == .wifi }
        let scans = await link.scans
        try await until { await link.scans >= scans + 2 }
        #expect(await link.attempts == [.usb, .wifi])
        await link.attach([])
        try await until { m.usbDevices.isEmpty }
        await link.attach([phone])
        try await until { m.state == .ready && m.channel == .usb }
        #expect(await link.attempts == [.usb, .wifi, .usb])
        await m.quit()
    }

    @Test func usbSelectionMustMatchTheConnectedSessionEvenBeforeBinding() async throws {
        await link.attach([phone])
        await link.changeIdentity(to: "other")
        let m = model()
        m.searchUSB()
        try await until { m.usbDevices == [phone] }
        m.chooseUSB(phone)
        try await until { m.state == .blocked(.identity) }
        m.confirm(autoSync: true)
        m.poll()
        #expect(store.saved == nil && m.proposed == nil)
        #expect(source.reads == 0)
        await m.quit()
    }

    @Test func rapidReattachmentIsDetectedEvenWithoutAnEmptyScan() async throws {
        await link.attach([phone])
        let m = bound()
        try await until { m.channel == .usb && m.state == .ready }
        await link.reattachBeforeNextScan()
        try await until { await link.attempts.count >= 2 && m.state == .ready }
        #expect(m.channel == .usb)
        #expect(await link.attempts == [.usb, .usb])
        await m.quit()
    }

    @Test func rapidReattachmentAfterWiFiConnectReturnsToUSB() async throws {
        await link.attach([phone])
        let m = bound()
        try await until { m.channel == .usb && m.state == .ready }
        await link.unplug(reattachOnWiFi: phone)
        try await until { await link.attempts.count >= 3 && m.state == .ready }
        #expect(m.channel == .usb)
        #expect(await link.attempts == [.usb, .wifi, .usb])
        await m.quit()
    }

    @Test func persistentUSBFailurePreservesWiFiUntilRetry() async throws {
        await link.attach([phone], failure: .incompatible)
        let m = bound()
        try await until { m.channel == .wifi && m.state == .ready && m.usbProblem == .incompatible }
        let scans = await link.scans
        await link.attach([phone])
        try await until { await link.scans >= scans + 2 }
        #expect(await link.attempts == [.usb, .wifi])
        m.retry()
        try await until { m.channel == .usb && m.state == .ready }
        #expect(m.usbProblem == nil)
        await m.quit()
    }

    @Test func usbCanRecoverFromDeniedBonjourButNeverFromDeniedClipboard() async throws {
        await link.denyDiscovery()
        let m = bound()
        try await until { m.state == .blocked(.permission) && !m.clipboardDenied }
        await link.attach([phone])
        try await until { m.channel == .usb && m.state == .ready }
        await link.lock(true)
        try await until { m.state == .locked }
        source.copy("locked")
        m.poll()
        #expect(source.reads == 0)
        await link.lock(false)
        try await until { m.state == .ready }
        m.poll()
        source.version += 1
        source.sample = .denied
        m.poll()
        #expect(m.state == .blocked(.permission) && m.clipboardDenied)
        m.setConnectionMode(.wifi)
        m.sleep()
        m.wake()
        m.poll()
        #expect(m.clipboardDenied && m.state == .blocked(.permission))
        #expect(await link.attempts == [.usb])
        #expect(await link.writes.isEmpty)
        await m.quit()
    }

    @Test func changingModeWhilePausedOnlyPersistsThePreference() async throws {
        let m = bound(.wifi)
        try await until { m.state == .ready }
        m.setAutoSync(false)
        await link.attach([phone])
        m.setConnectionMode(.usb)
        m.poll()
        #expect(m.state == .disabled && m.channel == nil)
        #expect(store.saved?.mode == .usb && store.saved?.autoSync == false)
        #expect(await link.scans == 0)
        #expect(source.reads == 0)
        m.setAutoSync(true)
        try await until { m.channel == .usb && m.state == .ready }
        store.failSave = true
        m.setConnectionMode(.automatic)
        #expect(m.state == .blocked(.storage) && store.saved == nil)
        m.poll()
        #expect(source.reads == 0)
        await m.quit()
    }

    @Test func explicitModesPersistAndExcludeTheOtherTransport() async throws {
        await link.attach([phone])
        let m = bound(.wifi)
        try await until { m.state == .ready && m.channel == .wifi }
        #expect(m.connectionMode == .wifi)
        #expect(await link.scans == 0)
        m.setConnectionMode(.usb)
        try await until { m.state == .ready && m.channel == .usb }
        #expect(store.saved?.mode == .usb)
        await m.quit()

        let unauthorized = USBDevice(serial: phone.serial, label: phone.label, state: .unauthorized)
        await link.attach([unauthorized])
        let scans = await link.scans
        let discoveries = await link.discoveries
        let next = model()
        next.launch()
        try await until { await link.scans >= scans + 2 }
        #expect(next.connectionMode == .usb)
        #expect(next.state == .searching && next.channel == .usb)
        next.poll()
        #expect(source.reads == 0)
        #expect(await link.discoveries == discoveries)
        await link.attach([phone])
        try await until { next.state == .ready && next.channel == .usb }
        await link.unplug()
        try await until { next.state != .ready }
        next.poll()
        #expect(source.reads == 0)
        #expect(await link.discoveries == discoveries)
        #expect(await link.attempts == [.wifi, .usb, .usb])
        await next.quit()
    }
}
