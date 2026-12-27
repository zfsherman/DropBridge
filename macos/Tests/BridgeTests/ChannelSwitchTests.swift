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
    private var wireless = ["phone": TestLink.endpoint]
    private var labels: [String: String] = [:]
    private var usbOnly: Set<String> = []
    private var scanFailure: Problem?
    private var holdScans = false
    private var heldScans: [CheckedContinuation<Void, Never>] = []
    private var events: [UUID: AsyncStream<PhoneEvent>.Continuation] = [:]
    private var heldWrite: CheckedContinuation<Void, Never>?
    private var holdNext = false
    private(set) var scans = 0
    private(set) var discoveries = 0
    private(set) var attempts: [SyncChannel] = []
    private(set) var usbTargets: [String] = []
    private(set) var expectedIDs: [String?] = []
    private(set) var writes: [String] = []
    private(set) var writeChannels: [SyncChannel] = []
    private var channels: [UUID: SyncChannel] = [:]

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

    func advertise(_ phones: [String: Endpoint]) { wireless = phones }
    func describe(_ serial: String, label: String, usbOnly only: Bool = false) {
        labels[serial] = label
        if only { usbOnly.insert(serial) }
    }
    func failScans(_ problem: Problem?) { scanFailure = problem }
    func holdUSBScans() { holdScans = true }
    var hasHeldScan: Bool { !heldScans.isEmpty }
    func releaseUSBScans() {
        holdScans = false
        heldScans.forEach { $0.resume() }
        heldScans = []
    }
    var openSessions: Int { events.count }

    func lock(_ locked: Bool) {
        for output in events.values { output.yield(.locked(locked)) }
    }

    func usbDevices() async throws -> [USBDevice] {
        scans += 1
        if holdScans { await withCheckedContinuation { heldScans.append($0) } }
        if let scanFailure { throw scanFailure }
        return devices
    }

    func discover() -> AsyncStream<[Candidate]> {
        discoveries += 1
        if discoveryDenied || wirelessOutOfRange { return AsyncStream { $0.finish() } }
        let list = wireless.sorted { $0.key < $1.key }.map {
            Candidate(endpoint: $0.value, label: labels[$0.key] ?? "Pixel 6", hint: $0.key)
        }
        return AsyncStream {
            $0.yield(list)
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
        return open(wireless.first { $0.value == endpoint }?.key ?? "phone", over: .wifi)
    }

    func connectUSB(_ device: USBDevice, expectedID: String?) throws -> Session {
        attempts.append(.usb)
        expectedIDs.append(expectedID)
        usbTargets.append(device.serial)
        if let usbFailure { throw usbFailure }
        return open(reportedSerial ?? device.serial, over: .usb)
    }

    private func open(_ serial: String, over channel: SyncChannel) -> Session {
        #expect(events.isEmpty, "Close the previous session before establishing another")
        let id = UUID()
        let (stream, output) = AsyncStream<PhoneEvent>.makeStream()
        events[id] = output
        channels[id] = channel
        return Session(id: id, deviceID: serial, label: labels[serial] ?? "Pixel 6", locked: false,
                       events: stream, supportsWireless: !usbOnly.contains(serial))
    }

    func holdNextWrite() { holdNext = true }

    func acknowledge() {
        heldWrite?.resume()
        heldWrite = nil
    }

    func write(_ frame: TextFrame, in session: Session) async -> Ack {
        #expect(events[session.id] != nil)
        writes.append(frame.text)
        if let channel = channels[session.id] { writeChannels.append(channel) }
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

    // MARK: - Multiple devices

    private let redmi = USBDevice(serial: "redmi", label: "Redmi 8A", state: .authorized)
    private static let redmiEndpoint = Endpoint(host: "192.168.1.8", port: 36000)

    private func pixelBinding(_ autoSync: Bool, _ mode: ConnectionMode = .automatic) -> Binding {
        Binding(deviceID: "phone", label: "Pixel 6", autoSync: autoSync, mode: mode)
    }

    private func redmiBinding(_ autoSync: Bool, _ mode: ConnectionMode = .usb) -> Binding {
        Binding(deviceID: "redmi", label: "Redmi 8A", autoSync: autoSync, mode: mode)
    }

    private func launched(_ devices: [Binding], active: String = "phone") async -> Coordinator {
        await link.describe("redmi", label: "Redmi 8A")
        store.savedSet = BindingSet(activeDeviceID: active, devices: devices)
        let m = model()
        m.launch()
        return m
    }

    /// Nothing is left that could still scan, discover or connect later.
    private func isIdle(_ m: Coordinator) -> Bool {
        m.operation == nil && m.usbObserver == nil && m.usbRefresh == nil
    }

    /// Scans run one after another, so two more starting means at least one
    /// complete result was handled after this call.
    private func untilNextScanIsHandled() async throws {
        let scans = await link.scans
        try await until { await link.scans >= scans + 2 }
    }

    @Test func switchingClosesOldSessionHonorsTargetAndNeverReplays() async throws {
        await link.attach([phone, redmi])
        let m = await launched([pixelBinding(true, .wifi), redmiBinding(true, .usb)])
        try await until { m.state == .ready && m.channel == .wifi }
        await link.holdNextWrite()
        source.copy("for pixel")
        m.poll()
        try await until { await link.writes == ["for pixel"] }
        source.copy("queued for pixel")
        m.poll()

        m.switchDevice(to: "redmi")
        #expect(m.binding?.deviceID == "redmi" && m.connectionMode == .usb)
        #expect(m.state == .searching && m.delivery == .waiting)
        #expect(store.savedSet.activeDeviceID == "redmi")
        source.copy("copied while switching")
        m.poll()
        try await until { m.state == .ready && m.channel == .usb }
        #expect(await link.openSessions == 1)
        m.poll()
        #expect(m.delivery == .waiting)
        source.copy("for redmi")
        m.poll()
        try await until { await link.writes.count == 2 }
        #expect(await link.writes == ["for pixel", "for redmi"])
        #expect(await link.usbTargets == ["redmi"])

        m.switchDevice(to: "phone")
        try await until { m.state == .ready && m.channel == .wifi }
        m.poll()
        #expect(m.connectionMode == .wifi && m.delivery == .waiting)
        #expect(await link.expectedIDs == ["phone", "redmi", "phone"])
        #expect(await link.writes.count == 2)
        #expect(store.savedSet.devices == [pixelBinding(true, .wifi), redmiBinding(true, .usb)])
        await m.quit()
    }

    @Test func switchingToPausedDeviceStaysPausedAndInvalidTargetsAreIgnored() async throws {
        await link.attach([redmi])
        let m = await launched([pixelBinding(true, .wifi), redmiBinding(false)])
        try await until { m.state == .ready }
        m.switchDevice(to: "missing")
        m.switchDevice(to: "phone")
        #expect(m.state == .ready && m.activeDeviceID == "phone")

        m.switchDevice(to: "redmi")
        #expect(m.state == .disabled && m.channel == nil)
        source.copy("private")
        m.poll()
        #expect(isIdle(m) && source.reads == 0)
        try await until { await link.openSessions == 0 }
        #expect(await link.attempts == [.wifi])
        #expect(await link.scans == 0)

        m.sleep()
        m.switchDevice(to: "phone")
        #expect(m.state == .asleep && store.savedSet.activeDeviceID == "phone")
        m.wake()
        try await until { m.state == .ready }
        #expect(store.savedSet.devices == [pixelBinding(true, .wifi), redmiBinding(false)])
        await m.quit()
    }

    @Test func switchFailingToPersistFailsClosed() async throws {
        let m = await launched([pixelBinding(true, .wifi), redmiBinding(true)])
        try await until { m.state == .ready }
        store.failSave = true
        m.switchDevice(to: "redmi")
        #expect(m.state == .blocked(.storage))
        #expect(m.bindings.isEmpty && m.activeDeviceID == nil && store.savedSet == BindingSet())
        source.copy("private")
        m.poll()
        #expect(source.reads == 0)
        await m.quit()
        #expect(await link.openSessions == 0)
    }

    @Test func pluggingInAnotherBoundPhoneNeverSwitches() async throws {
        let m = await launched([pixelBinding(true), redmiBinding(true)])
        try await until { m.state == .ready && m.channel == .wifi }
        await link.attach([redmi])
        try await until { m.usbDevices == [redmi] }
        try await untilNextScanIsHandled()
        #expect(m.activeDeviceID == "phone" && m.state == .ready && m.channel == .wifi)
        #expect(await link.usbTargets.isEmpty)
        await m.quit()
    }

    @Test(arguments: [true, false], [SyncChannel.usb, .wifi, nil])
    func cancellingAddRestoresTheActiveDevice(autoSync: Bool, channel: SyncChannel?) async throws {
        // The original phone is reachable both ways and must still be left alone.
        await link.attach([phone, redmi])
        await link.advertise(["phone": TestLink.endpoint, "redmi": Self.redmiEndpoint])
        // Block the channel being used, to prove the old mode doesn't restrict it.
        let original = pixelBinding(autoSync, channel == .usb ? .wifi : .usb)
        let m = await launched([original])
        try await until { m.state == (autoSync ? .ready : .disabled) }
        let attempts = await link.attempts.count

        m.beginAddingDevice(via: channel)
        #expect(m.addingDevice && m.binding == original)
        #expect(m.state == (channel == nil ? .unbound : .searching) && m.channel == channel)
        switch channel {
        case .usb:
            try await until { m.usbDevices == [phone, redmi] }
            try await untilNextScanIsHandled()
        case .wifi:
            try await until { m.candidates.count == 2 }
            await m.operation?.value
        case nil: #expect(isIdle(m))
        }
        source.copy("copied while adding")
        m.poll()
        #expect(m.state == (channel == nil ? .unbound : .searching))
        try await until { await link.openSessions == 0 }
        #expect(await link.attempts.count == attempts)
        #expect(source.reads == 0)

        if channel == .usb { m.chooseUSB(redmi) }
        if channel == .wifi { m.choose(Self.redmiEndpoint) }
        if channel != nil {
            try await until { m.state == .confirming }
            #expect(m.proposed?.deviceID == "redmi")
        }
        #expect(store.savedSet == BindingSet(activeDeviceID: "phone", devices: [original]))

        if autoSync { m.cancel() } else { m.cancelAddingDevice() }
        #expect(!m.addingDevice && m.proposed == nil)
        try await until { m.state == (autoSync ? .ready : .disabled) }
        try await until { await link.openSessions == (autoSync ? 1 : 0) }
        m.poll()
        #expect(m.delivery == .waiting)
        #expect(await link.writes.isEmpty)
        #expect(store.savedSet == BindingSet(activeDeviceID: "phone", devices: [original]))
        await m.quit()
    }

    @Test func bannerBindingConfirmsAndActivatesTheNewDevice() async throws {
        await link.describe("redmi", label: "Redmi 8A", usbOnly: true)
        await link.attach([redmi])
        let m = await launched([pixelBinding(true)])
        try await until { m.state == .ready && m.usbDevices == [redmi] }
        m.beginBindingUSB(USBDevice(serial: "redmi", label: "Redmi 8A", state: .unauthorized))
        m.beginBindingUSB(USBDevice(serial: "absent", label: "Other", state: .authorized))
        #expect(!m.addingDevice && m.state == .ready)

        m.beginBindingUSB(redmi)
        #expect(m.addingDevice && m.state == .connecting && m.channel == .usb)
        try await until { m.state == .confirming }
        #expect(m.proposed == Binding(deviceID: "redmi", label: "Redmi 8A", autoSync: false,
                                      mode: .usb, supportsWireless: false))
        source.copy("before consent")
        m.poll()
        #expect(source.reads == 0)
        m.confirm(autoSync: true)
        #expect(m.state == .ready && !m.addingDevice && m.proposed == nil)
        let expected = Binding(deviceID: "redmi", label: "Redmi 8A", autoSync: true, supportsWireless: false)
        #expect(m.binding == expected && m.bindings == [pixelBinding(true), expected])
        #expect(store.savedSet == BindingSet(activeDeviceID: "redmi", devices: m.bindings))
        m.poll()
        #expect(m.delivery == .waiting)

        // Android 10 stays on USB whatever is requested.
        m.setConnectionMode(.automatic)
        m.setConnectionMode(.wifi)
        #expect(m.connectionMode == .usb && m.state == .ready && m.channel == .usb)
        #expect(store.savedSet.active == expected)

        // Already bound devices are switched to, never bound twice.
        m.refreshUSBDevices()
        try await until { m.usbDevices == [redmi] }
        m.beginBindingUSB(redmi)
        #expect(!m.addingDevice && m.state == .ready)
        await m.quit()
    }

    @Test func unconfirmedPhoneCannotUseTheSuspendedDevicesConsent() async throws {
        await link.attach([redmi])
        let m = await launched([pixelBinding(true)])
        try await until { m.state == .ready && m.usbDevices == [redmi] }
        m.beginBindingUSB(redmi)
        try await until { m.state == .confirming }
        await link.lock(true)
        try await until { m.locked }
        #expect(m.state == .confirming)
        await link.lock(false)
        try await until { !m.locked }
        #expect(m.state == .confirming)
        m.setAutoSync(true)
        m.setConnectionMode(.wifi)
        #expect(m.state == .confirming && m.connectionMode == .automatic)
        source.copy("private")
        m.poll()
        #expect(source.reads == 0)

        // Pausing still counts for the suspended device, without ending the flow.
        m.setAutoSync(false)
        #expect(m.state == .confirming && m.addingDevice)
        #expect(store.savedSet.devices == [pixelBinding(false)])
        m.cancel()
        #expect(m.state == .disabled)
        #expect(await link.writes.isEmpty)
        await m.quit()
    }

    @Test(arguments: [(ConnectionMode.wifi, SyncChannel.usb, SyncChannel.wifi), (.usb, .wifi, .usb)])
    func readdingAKnownDeviceNeverSyncsOverAnExcludedChannel(
        mode: ConnectionMode, verifying: SyncChannel, permitted: SyncChannel
    ) async throws {
        await link.attach([phone])
        let m = await launched([pixelBinding(false, mode)])
        m.beginAddingDevice(via: verifying)
        if verifying == .usb {
            try await until { m.usbDevices == [phone] }
            m.chooseUSB(phone)
        } else {
            try await until { !m.candidates.isEmpty }
            m.choose(TestLink.endpoint)
        }
        try await until { m.state == .confirming }
        #expect(m.channel == verifying && m.proposed?.mode == mode)

        source.copy("before consent")
        m.confirm(autoSync: true)
        #expect(m.state == .searching && m.channel == permitted && !m.addingDevice)
        source.copy("while reconnecting")
        m.poll()
        #expect(source.reads == 0)
        // SwitchLink also fails if a session opens before the previous one closes.
        try await until { m.state == .ready }
        #expect(m.channel == permitted)
        #expect(await link.openSessions == 1)
        #expect(await link.attempts == [verifying, permitted])
        m.poll()
        #expect(m.delivery == .waiting)
        source.copy("fresh")
        m.poll()
        try await until { if case .sent = m.delivery { return true }; return false }
        #expect(await link.writes == ["fresh"])
        #expect(await link.writeChannels == [permitted])
        #expect(store.savedSet == BindingSet(activeDeviceID: "phone", devices: [pixelBinding(true, mode)]))
        await m.quit()
    }

    @Test func failedAddStopsWithoutFallingBackAndRetriesOnlyTheNewDevice() async throws {
        await link.attach([redmi], failure: .network)
        let m = await launched([pixelBinding(true)])
        try await until { m.state == .ready && m.usbDevices == [redmi] }
        m.beginBindingUSB(redmi)
        try await until { m.state == .blocked(.network) }
        #expect(isIdle(m) && m.addingDevice && m.retryIn == nil)
        #expect(await link.attempts == [.wifi, .usb])

        await link.attach([redmi])
        m.retry()
        #expect(m.addingDevice && m.state == .searching && m.channel == .usb)
        try await until { m.usbDevices == [redmi] }
        #expect(await link.attempts == [.wifi, .usb])
        m.cancel()
        try await until { m.state == .ready && m.channel == .wifi }
        #expect(m.activeDeviceID == "phone" && store.savedSet.devices == [pixelBinding(true)])
        await m.quit()
    }

    @Test func sleepingWhileAddingWakesToTheChooserUntilCancelled() async throws {
        let m = await launched([pixelBinding(true)])
        try await until { m.state == .ready }
        m.beginAddingDevice(via: .usb)
        m.sleep()
        #expect(m.state == .asleep)
        m.beginAddingDevice()
        #expect(m.state == .asleep)
        m.wake()
        #expect(m.state == .unbound && m.addingDevice && isIdle(m))
        #expect(await link.attempts == [.wifi])
        m.beginAddingDevice()
        m.sleep()
        m.cancelAddingDevice()
        #expect(m.state == .asleep && !m.addingDevice)
        m.wake()
        try await until { m.state == .ready }
        #expect(m.activeDeviceID == "phone")
        await m.quit()
    }

    @Test func aFormerDevicesUSBFailureDoesNotBlockTheNextDevice() async throws {
        await link.attach([phone, redmi], failure: .incompatible)
        await link.advertise(["phone": TestLink.endpoint, "redmi": Self.redmiEndpoint])
        let m = await launched([pixelBinding(true)])
        try await until { m.state == .ready && m.usbProblem == .incompatible }
        await link.attach([phone, redmi])
        m.beginAddingDevice(via: .wifi)
        try await until { m.candidates.count == 2 }
        m.choose(Self.redmiEndpoint)
        try await until { m.state == .confirming }
        m.confirm(autoSync: true)
        try await until { m.state == .ready && m.channel == .usb }
        #expect(m.usbProblem == nil && m.activeDeviceID == "redmi")
        #expect(await link.usbTargets == ["phone", "redmi"])
        await m.quit()
    }

    @Test func reconnectBackoffDoesNotCarryOverToAnotherDevice() async throws {
        await link.attach([phone, redmi], failure: .network)
        let m = await launched([pixelBinding(true, .usb), redmiBinding(true)])
        try await until { m.retryIn == 2 }
        m.retry()
        try await until { m.retryIn == 5 }
        m.switchDevice(to: "redmi")
        #expect(m.retryIn == nil)
        try await until { m.state == .interrupted }
        #expect(m.retryIn == 2)
        #expect(await link.usbTargets == ["phone", "phone", "redmi"])
        await m.quit()
    }

    @Test func passiveRefreshListsDevicesWithoutConnectingOrPolling() async throws {
        await link.attach([phone, redmi])
        let m = await launched([pixelBinding(false), redmiBinding(false)])
        #expect(m.state == .disabled)
        m.refreshUSBDevices()
        await m.usbRefresh?.value
        #expect(m.usbDevices == [phone, redmi])
        #expect(m.state == .disabled && m.channel == nil)
        #expect(m.operation == nil && m.usbObserver == nil)
        #expect(await link.scans == 1)
        #expect(await link.attempts.isEmpty)

        m.setConnectionMode(.wifi)
        m.setAutoSync(true)
        try await until { m.state == .ready && m.channel == .wifi }
        #expect(m.usbDevices.isEmpty)
        m.refreshUSBDevices()
        await m.usbRefresh?.value
        #expect(m.usbDevices == [phone, redmi])
        await link.failScans(.missingADB)
        m.refreshUSBDevices()
        await m.usbRefresh?.value
        #expect(m.usbObserver == nil)
        #expect(m.state == .ready && m.channel == .wifi && m.usbProblem == nil)
        #expect(m.usbDevices == [phone, redmi])
        #expect(await link.scans == 3)
        #expect(await link.attempts == [.wifi])

        // A late result from before a pause must not reappear.
        await link.failScans(nil)
        await link.holdUSBScans()
        m.refreshUSBDevices()
        try await until { await link.hasHeldScan }
        let late = try #require(m.usbRefresh)
        m.setAutoSync(false)
        await link.releaseUSBScans()
        await late.value
        #expect(m.usbDevices.isEmpty && m.state == .disabled)
        m.sleep()
        m.refreshUSBDevices()
        #expect(isIdle(m))
        #expect(await link.scans == 4)
        await m.quit()
    }

    @Test func forgettingAnotherDeviceKeepsTheActiveSession() async throws {
        let m = await launched([redmiBinding(true), pixelBinding(true, .wifi)])
        try await until { m.state == .ready }
        #expect(m.nextDeviceAfterForgetting("redmi") == nil)
        await link.holdNextWrite()
        source.copy("in flight")
        m.poll()
        try await until { await link.writes == ["in flight"] }
        m.forget(deviceID: "redmi")
        m.forget(deviceID: "missing")
        #expect(m.state == .ready && m.delivery == .sending)
        #expect(store.savedSet == BindingSet(activeDeviceID: "phone", devices: [pixelBinding(true, .wifi)]))
        await link.acknowledge()
        try await until { if case .sent = m.delivery { return true }; return false }
        source.copy("next")
        m.poll()
        try await until { await link.writes == ["in flight", "next"] }
        #expect(await link.attempts == [.wifi])
        await m.quit()
    }

    @Test func forgettingTheActiveDeviceFallsBackWithoutEnablingSync() async throws {
        let spare = Binding(deviceID: "spare", label: "Spare", autoSync: false)
        let m = await launched([redmiBinding(false), pixelBinding(true, .wifi), spare])
        try await until { m.state == .ready }
        #expect(m.nextDeviceAfterForgetting("phone") == spare)
        m.forget()
        #expect(m.state == .disabled && m.binding == spare)
        #expect(store.savedSet == BindingSet(activeDeviceID: "spare", devices: [redmiBinding(false), spare]))
        // Nothing follows the last device, so the previous one takes over.
        #expect(m.nextDeviceAfterForgetting("spare") == redmiBinding(false))
        m.forget(deviceID: "spare")
        #expect(m.state == .disabled && m.binding == redmiBinding(false))
        source.copy("private")
        m.poll()
        #expect(isIdle(m) && source.reads == 0)
        #expect(await link.attempts == [.wifi])
        #expect(m.nextDeviceAfterForgetting("redmi") == nil)
        m.forget()
        #expect(m.state == .unbound && m.bindings.isEmpty && m.activeDeviceID == nil)
        #expect(store.savedSet == BindingSet())
        await m.quit()
        #expect(await link.openSessions == 0)
    }

    @Test func forgettingResumesAnEnabledFallbackButNotWhileAsleep() async throws {
        await link.attach([redmi])
        let m = await launched([pixelBinding(false), redmiBinding(true)])
        #expect(m.state == .disabled)
        source.copy("old")
        m.sleep()
        m.forget()
        #expect(m.state == .asleep && m.activeDeviceID == "redmi")
        m.wake()
        try await until { m.state == .ready && m.channel == .usb }
        m.poll()
        #expect(m.delivery == .waiting)
        #expect(await link.writes.isEmpty)
        await m.quit()
    }
}
