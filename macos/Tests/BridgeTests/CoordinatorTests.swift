import Foundation
import Testing
@testable import BridgeCore

@MainActor
struct CoordinatorTests {
    let source = TestSource()
    let store = TestStore()
    let link = TestLink()

    func model() -> Coordinator {
        Coordinator(link: link, source: source, store: store, automaticTimers: false)
    }

    func until(_ condition: () async -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await condition()) {
            guard ContinuousClock.now < limit else { throw Problem.timeout }
            await Task.yield()
        }
    }

    func connected() async throws -> Coordinator {
        let m = model()
        m.choose(TestLink.endpoint)
        try await until { m.state == .confirming }
        m.poll()
        #expect(source.reads == 0)
        m.confirm(autoSync: true)
        #expect(m.state == .ready)
        return m
    }

    @Test func relaunchRemembersBothChoices() async throws {
        let first = try await connected()
        await first.quit()
        source.copy("A")
        let next = model()
        next.launch()
        try await until { next.state == .ready }
        next.poll()
        source.copy("B")
        next.poll()
        try await until { await link.writes == ["B"] }
        next.setAutoSync(false)
        await link.reply()
        await next.quit()
        let third = model()
        third.launch()
        let reads = source.reads
        source.copy("C")
        third.poll()
        #expect(third.state == .disabled)
        #expect(reads == source.reads)
        #expect(await link.writes == ["B"])
        third.forget()
        #expect(store.saved == nil)
        await third.quit()
    }

    @Test func coalescesAndSkipsNewerSensitiveItem() async throws {
        let m = try await connected()
        source.copy("A"); m.poll()
        try await until { await link.writes == ["A"] }
        source.copy("B"); m.poll()
        source.copy("C"); m.poll()
        await link.reply()
        try await until { await link.writes == ["A", "C"] }
        source.copy("D"); m.poll()
        source.version += 1
        source.sample = .skipped(count: source.version, reason: .sensitive)
        m.poll()
        await link.reply()
        #expect(m.delivery == .skipped(.sensitive))
        source.copy("E"); m.poll()
        try await until { await link.writes == ["A","C","E"] }
        await m.quit()
    }

    @Test func lockAndReconnectResetBaseline() async throws {
        let m = try await connected()
        await link.signal(.locked(true))
        try await until { m.state == .locked }
        source.copy("while locked"); m.poll()
        #expect(source.reads == 0)
        await link.signal(.locked(false))
        try await until { m.state == .ready }
        m.poll()
        await link.signal(.disconnected(.network))
        try await until { m.state == .interrupted }
        #expect(m.retryIn == 2)
        source.copy("offline")
        m.retry()
        try await until { m.state == .ready }
        m.poll()
        source.copy("fresh"); m.poll()
        try await until { await link.writes == ["fresh"] }
        m.setAutoSync(false)
        await link.reply()
        m.setAutoSync(true)
        try await until { m.state == .ready }
        #expect(m.delivery == .waiting)
        await m.quit()
    }

    @Test func newPortWakesBackoffWithoutReplayingOfflineCopy() async throws {
        let m = try await connected()
        await link.rotatePort()
        source.copy("before reconnection")
        await link.signal(.disconnected(.network))
        try await until { await link.endpoints.count == 2 && m.state == .ready }
        let ports = await link.endpoints.map(\.port)
        #expect(ports == [35_000, 35_001])
        #expect(m.retryIn == nil)
        m.poll()
        source.copy("fresh")
        m.poll()
        try await until { await link.writes.count == 1 }
        #expect(await link.writes == ["fresh"])
        await m.quit()
    }

    @Test func deviceMismatchAndFailedSaveStopReading() async throws {
        let m = try await connected()
        m.sleep()
        await link.changeTarget()
        m.wake()
        try await until { m.state == .blocked(.identity) }
        m.sleep()
        m.wake()
        #expect(m.state == .blocked(.identity))
        source.copy("private"); m.poll()
        #expect(source.reads == 0)
        store.failSave = true
        m.setAutoSync(false)
        #expect(m.state == .blocked(.storage))
        #expect(store.saved == nil)
        await m.quit()
    }

    @Test func lateConnectionClosesBeforeNextAttemptAndShutdown() async throws {
        let m = model()
        await link.delayConnection()
        m.choose(TestLink.endpoint)
        try await until { await link.lifecycle == ["connect"] }
        m.choose(TestLink.endpoint)
        await link.releaseConnection()
        try await until { m.state == .confirming }
        #expect(await link.lifecycle == ["connect", "close", "connect"])
        await m.quit()
        #expect(await link.lifecycle == ["connect", "close", "connect", "close", "shutdown"])
    }

    @Test func supersededBeforeTaskStarts() async throws {
        let m = try await connected()
        source.copy("stale"); m.poll()
        source.copy("current"); m.poll()
        try await until { await link.writes == ["current"] }
        await m.quit()
    }

    @Test(arguments: [TestLink.Reply.timeout, .wrongSequence, .wrongSession])
    func uncertainWriteDropsQueueAndNeverReplays(_ reply: TestLink.Reply) async throws {
        let m = try await connected()
        source.copy("in flight")
        m.poll()
        try await until { await link.writes == ["in flight"] }
        source.copy("queued")
        m.poll()
        await link.reply(reply)
        try await until { m.state == .interrupted }
        #expect(m.delivery == .unknown)
        m.retry()
        try await until { m.state == .ready }
        m.poll()
        #expect(m.delivery == .waiting)
        source.copy("new copy")
        m.poll()
        try await until { await link.writes.count == 2 }
        #expect(await link.writes == ["in flight", "new copy"])
        await m.quit()
    }

    @Test func denialDuringWriteStopsAllSubsequentReads() async throws {
        let m = try await connected()
        source.copy("in flight")
        m.poll()
        try await until { await link.writes.count == 1 }
        source.copy("queued")
        m.poll()
        source.version += 1
        source.sample = .denied
        m.poll()
        #expect(m.state == .blocked(.permission))
        #expect(m.clipboardDenied)
        #expect(m.retryIn == nil)
        m.sleep()
        m.wake()
        #expect(m.state == .blocked(.permission))
        #expect(m.clipboardDenied)
        await link.reply()
        let reads = source.reads
        source.copy("private")
        m.poll()
        #expect(source.reads == reads)
        m.retry()
        try await until { m.state == .ready }
        m.poll()
        await m.quit()
        #expect(await link.writes == ["in flight"])
    }

    @Test func utf8LimitAndChangedDuringReadDoNotLeakPendingText() async throws {
        let m = try await connected()
        let boundary = String(repeating: "🙂", count: 16_384)
        source.copy("")
        m.poll()
        #expect(m.delivery == .skipped(.empty))
        source.copy(boundary + "x")
        m.poll()
        #expect(m.delivery == .skipped(.tooLarge))
        source.copy(boundary)
        m.poll()
        try await until { await link.writes.count == 1 }
        source.copy("obsolete")
        m.poll()
        source.version += 1
        source.sample = .changedDuringRead
        m.poll()
        await link.reply()
        source.copy("new")
        m.poll()
        try await until { await link.writes.count == 2 }
        #expect(await link.writes == [boundary, "new"])
        await m.quit()
    }

    @Test func realReaderStartsOnlyAfterOptInAndSkipsPriorCopy() async throws {
        let m = Coordinator(link: link, source: source, store: store)
        m.choose(TestLink.endpoint)
        try await until { m.state == .confirming }
        m.confirm(autoSync: false)
        #expect(store.saved?.autoSync == false)
        #expect(m.state == .disabled)
        source.copy("old")
        m.setAutoSync(true)
        try await until { m.state == .ready }
        try await until { source.reads > 0 }
        source.copy("fresh")
        try await until { await link.writes.count == 1 }
        #expect(await link.writes == ["fresh"])
        await link.reply()
        try await until { if case .sent = m.delivery { return true }; return false }
        await m.quit()
    }

    @Test func failureToDeleteRevokesPriorFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileBindingStore(directory: dir)
        try store.save(Binding(deviceID: "abc", label: "Pixel", autoSync: true))
        let file = dir.appendingPathComponent("device.json")
        let bytes = try Data(contentsOf: file)
        try store.remove()
        try bytes.write(to: file)
        #expect(try store.load()?.autoSync == false)
    }

    @Test func deniedDiscoveryIsNotRetried() async throws {
        let m = try await connected()
        await link.denyDiscovery()
        m.sleep()
        m.wake()
        try await until { m.state == .blocked(.permission) }
        #expect(!m.clipboardDenied)
        #expect(m.retryIn == nil)
        #expect(source.reads == 0)
        await m.quit()
    }

    @Test func privateBindingFileAndCorruptInput() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileBindingStore(directory: dir)
        var binding = Binding(deviceID: "abc", label: "My Pixel", autoSync: true)
        try store.save(binding)
        #expect(try store.load() == binding)
        binding.autoSync = false
        try store.save(binding)
        #expect(try store.load() == binding)
        let file = dir.appendingPathComponent("device.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        try Data([255]).write(to: file)
        #expect(throws: (any Error).self) { try store.load() }
        try store.remove()
        #expect(try store.load() == nil)
    }

    @Test func multiDeviceStoreMigratesLegacyV1AndRevokesStaleConsent() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let permit = UUID()
        let v1 = #"{"value":{"deviceID":"pix1","label":"Pixel 6","autoSync":true},"permit":"\#(permit.uuidString)"}"#
        let file = dir.appendingPathComponent("device.json")
        try Data(v1.utf8).write(to: file)
        defaults.set(permit.uuidString, forKey: "autoSyncConsent-" + dir.path)

        let store = FileBindingStore(directory: dir, defaults: defaults)
        let migrated = try store.loadAll()
        #expect(migrated.activeDeviceID == "pix1")
        #expect(migrated.devices == [Binding(deviceID: "pix1", label: "Pixel 6", autoSync: true,
                                             mode: .automatic, supportsWireless: true)])

        defaults.removeObject(forKey: "autoSyncConsent-" + dir.path)
        let revoked = try store.loadAll()
        #expect(revoked.active?.autoSync == false)
    }

    @Test func multiDeviceStorePersistsSetEnforcesAPI29USBOnlyAndRejectsCorruptRecords() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = FileBindingStore(directory: dir, defaults: defaults)
        let pixel = Binding(deviceID: "pix1", label: "Pixel 6", autoSync: true, mode: .automatic, supportsWireless: true)
        let redmi = Binding(deviceID: "redmi1", label: "Redmi 8A", autoSync: false, mode: .wifi, supportsWireless: false)
        #expect(redmi.mode == .usb && redmi.effectiveMode == .usb)
        try store.saveAll(BindingSet(activeDeviceID: "redmi1", devices: [pixel, redmi]))

        let loaded = try store.loadAll()
        #expect(loaded.activeDeviceID == "redmi1")
        #expect(loaded.devices == [pixel, redmi])
        let file = dir.appendingPathComponent("device.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attrs[.posixPermissions] as? Int == 0o600)

        let bytes = try Data(contentsOf: file)
        try store.removeAll()
        try bytes.write(to: file)
        let replayed = try store.loadAll()
        #expect(replayed.devices.allSatisfy { !$0.autoSync })

        let duplicate = BindingSet(activeDeviceID: "pix1", devices: [pixel, pixel])
        #expect(throws: Problem.storage) { try store.saveAll(duplicate) }

        try store.saveAll(BindingSet())
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try store.loadAll() == BindingSet())
    }

    @Test func addingAppendsThenReconfirmingUpdatesInPlace() async throws {
        let m = try await connected()
        m.setConnectionMode(.wifi)
        let first = Binding(deviceID: "phone", label: "Pixel 6", autoSync: true, mode: .wifi)
        await link.changeTarget()
        m.beginAddingDevice(via: .wifi)
        try await until { !m.candidates.isEmpty }
        // The bound phone's announcement must not be picked automatically.
        #expect(m.state == .searching)
        m.choose(TestLink.endpoint)
        try await until { m.state == .confirming }
        #expect(store.savedSet.devices == [first])
        m.confirm(autoSync: false)
        let second = Binding(deviceID: "other", label: "Pixel 6", autoSync: false)
        #expect(m.state == .disabled && !m.addingDevice)
        #expect(m.bindings == [first, second] && m.activeDeviceID == "other")
        #expect(store.savedSet == BindingSet(activeDeviceID: "other", devices: [first, second]))

        m.setConnectionMode(.wifi)
        m.beginAddingDevice()
        m.choose(TestLink.endpoint)
        try await until { m.state == .confirming }
        #expect(m.proposed?.mode == .wifi)
        source.copy("before consent")
        m.confirm(autoSync: true)
        #expect(m.state == .ready && m.bindings.count == 2)
        #expect(m.binding == Binding(deviceID: "other", label: "Pixel 6", autoSync: true, mode: .wifi))
        m.poll()
        source.copy("fresh")
        m.poll()
        try await until { await link.writes == ["fresh"] }
        await m.quit()
    }

    @Test func failedConfirmationSaveClosesTheNewSession() async throws {
        let m = try await connected()
        await link.changeTarget()
        m.beginAddingDevice()
        m.choose(TestLink.endpoint)
        try await until { m.state == .confirming }
        store.failSave = true
        m.confirm(autoSync: true)
        #expect(m.state == .blocked(.storage) && !m.addingDevice && m.bindings.isEmpty)
        source.copy("private")
        m.poll()
        #expect(source.reads == 0)
        // Clearing the record is the way out of a storage failure.
        m.forget()
        #expect(m.state == .unbound)
        await m.quit()
    }

    @Test(arguments: [true, false]) func reconnectRefreshesMetadataOnly(saveFails: Bool) async throws {
        let other = Binding(deviceID: "other", label: "Other", autoSync: false)
        store.savedSet = BindingSet(activeDeviceID: "phone", devices: [
            Binding(deviceID: "phone", label: "Old name", autoSync: true, mode: .wifi), other,
        ])
        store.failSave = saveFails
        let m = model()
        m.launch()
        if saveFails {
            try await until { m.state == .blocked(.storage) }
            #expect(m.bindings.isEmpty)
        } else {
            try await until { m.state == .ready }
            #expect(store.savedSet == BindingSet(activeDeviceID: "phone", devices: [
                Binding(deviceID: "phone", label: "Pixel 6", autoSync: true, mode: .wifi), other,
            ]))
        }
        source.copy("copy")
        m.poll()
        #expect(source.reads == (saveFails ? 0 : 1))
        await m.quit()
    }
}
