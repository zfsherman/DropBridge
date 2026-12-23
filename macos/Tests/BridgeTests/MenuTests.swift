import AppKit
import Testing
@testable import BridgeCore
@testable import DropBridgeMac

@MainActor
struct MenuTests {
    @Test func menuBarIconUsesOnlyTemplateStrokes() throws {
        let image = MenuBarIcon.makeImage()
        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: 20, height: 20))
        let data = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: data))
        let middle = bitmap.pixelsWide / 2
        #expect(bitmap.colorAt(x: middle, y: 0)?.alphaComponent == 0)
        #expect(bitmap.colorAt(x: middle, y: bitmap.pixelsHigh - 1)?.alphaComponent == 0)
        #expect((0..<bitmap.pixelsHigh).contains { (bitmap.colorAt(x: middle, y: $0)?.alphaComponent ?? 0) > 0.4 })
    }

    @MainActor private final class Board: PasteboardReading {
        var changeCount = 0
        var canReadInBackground = true
        var reads = 0
        var pasteboardItems: [NSPasteboardItem]? {
            reads += 1
            return []
        }
    }

    private let board = Board()
    private let link = TestLink()
    private let store = TestStore()

    private func menu(defaults: UserDefaults = .standard, transport: (any PhoneLink)? = nil) -> MenuModel {
        let source = PasteboardSource(pasteboard: board)
        let coordinator = Coordinator(link: transport ?? link, source: source, store: store, automaticTimers: false)
        coordinator.launch()
        return MenuModel(coordinator: coordinator, defaults: defaults)
    }

    private func until(_ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < limit else { throw Problem.timeout }
            await Task.yield()
        }
    }

    @Test func discoveryRequiresExplicitChoiceAndConsent() async throws {
        let model = menu()
        let coordinator = model.coordinator
        #expect(coordinator.state == .unbound)
        model.search()
        try await until { !coordinator.candidates.isEmpty }
        #expect(coordinator.state == .searching)
        model.back()
        #expect(coordinator.state == .unbound)
        model.search()
        try await until { !coordinator.candidates.isEmpty }
        let device = try #require(coordinator.candidates.first)
        model.choose(device.endpoint)
        try await until { coordinator.state == .confirming }
        #expect(store.saved == nil)
        board.changeCount += 1
        coordinator.poll()
        #expect(board.reads == 0)
        model.confirm(autoSync: false)
        #expect(store.saved == Binding(deviceID: "phone", label: "Pixel 6", autoSync: false))
        #expect(coordinator.state == .disabled)
        await coordinator.quit()
        let next = menu()
        #expect(next.coordinator.state == .disabled)
        next.open(.settings)
        next.setAutoSync(true)
        try await until { next.coordinator.state == .ready }
        #expect(next.page == .settings)
        #expect(store.saved?.autoSync == true)
        next.coordinator.poll()
        #expect(board.reads == 0)
        next.setAutoSync(false)
        #expect(store.saved?.autoSync == false)
        next.open(.forget)
        next.back()
        #expect(next.page == .settings)
        next.forget()
        #expect(store.saved != nil)
        next.open(.forget)
        next.forget()
        #expect(next.page == .home)
        #expect(next.coordinator.state == .unbound)
        #expect(store.saved == nil)
        await next.coordinator.quit()
    }

    @Test func manualAddressSurvivesUnrelatedStateAndErrorRefresh() async throws {
        let model = menu()
        model.search()
        model.open(.manual)
        model.connectionAddress = "192.168.1.7:99999"
        model.submitAddress()
        let error = try #require(model.validationError)
        try await until { !model.coordinator.candidates.isEmpty }
        model.coordinator.sleep()
        model.coordinator.wake()
        #expect(model.page == .manual)
        #expect(model.validationError == error)
        #expect(model.connectionAddress == "192.168.1.7:99999")
        model.connectionAddress = " 192.168.1.7:35000 "
        model.submitAddress()
        try await until { model.coordinator.state == .confirming }
        #expect(model.validationError == nil)
        #expect(model.page == .home)
        model.confirm(autoSync: true)
        #expect(model.coordinator.state == .ready)
        #expect(model.connectionAddress.isEmpty)
        model.open(.settings)
        model.open(.privacy)
        model.back()
        #expect(model.page == .settings)
        await model.coordinator.quit()
    }

    @Test func pairingUsesSeparateAddressAndDoesNotGrantConsent() async throws {
        let model = menu()
        model.open(.manual)
        model.connectionAddress = "192.168.1.7:35000"
        model.open(.pair)
        model.pairingAddress = "192.168.1.7:0"
        model.code = "000123"
        model.submitPairing()
        #expect(model.validationError != nil)
        model.pairingAddress = "192.168.1.7:37000"
        model.code = "０００１２３"
        model.submitPairing()
        #expect(model.validationError?.contains("6 位") == true)
        #expect(model.coordinator.state == .unbound)
        model.code = "000123"
        model.submitPairing()
        #expect(model.code.isEmpty)
        try await until { !model.coordinator.candidates.isEmpty }
        #expect(model.coordinator.state == .searching)
        #expect(model.connectionAddress == "192.168.1.7:35000")
        #expect(store.saved == nil)
        #expect(board.reads == 0)
        await model.coordinator.quit()
    }

    @Test func backLeavesOnlyOneFormAndClearsTheCode() {
        let model = menu()
        model.open(.manual)
        model.connectionAddress = "192.168.1.7:35000"
        model.open(.pair)
        model.code = "000123"
        model.back()
        #expect(model.page == .manual)
        #expect(model.connectionAddress == "192.168.1.7:35000")
        #expect(model.code.isEmpty)
        model.back()
        #expect(model.page == .home)
        #expect(model.coordinator.state == .unbound)
    }

    @Test func closesAndFailedAttemptsDiscardCode() async throws {
        let model = menu(transport: RejectedPair())
        model.open(.pair)
        model.pairingAddress = "192.168.1.7:37001"
        model.code = "000001"
        model.clearSensitiveInput()
        #expect(model.code.isEmpty)
        model.code = "000002"
        model.submitPairing()
        try await until { model.coordinator.state == .blocked(.pairing) }
        #expect(model.code.isEmpty)
        #expect(store.saved == nil)
        model.open(.pair)
        #expect(model.code.isEmpty)
        model.back()
        #expect(model.coordinator.state == .blocked(.pairing))
        await model.coordinator.quit()
    }

    @Test func permissionDenialStopsReadingAndRequiresRetry() async throws {
        let model = menu()
        model.choose(TestLink.endpoint)
        try await until { model.coordinator.state == .confirming }
        model.confirm(autoSync: true)
        board.canReadInBackground = false
        board.changeCount += 1
        model.coordinator.poll()
        #expect(model.coordinator.state == .blocked(.permission))
        #expect(model.clipboardDenied)
        #expect(Recovery(.permission, clipboardDenied: model.clipboardDenied).title.contains("剪贴板"))
        #expect(Recovery(.permission, clipboardDenied: false).title.contains("网络"))
        board.canReadInBackground = true
        model.coordinator.poll()
        #expect(board.reads == 0)
        model.search()
        try await until { model.coordinator.state == .ready }
        #expect(!model.clipboardDenied)
        model.coordinator.poll()
        #expect(board.reads == 0)
        await model.coordinator.quit()
    }

    @Test func pickerPrefersInstalledPlatformToolsDirectory() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tools = home.appendingPathComponent("Library/Android/sdk/platform-tools", isDirectory: true)
        #expect(MenuController.defaultADBDirectory(home: home) == nil)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(MenuController.defaultADBDirectory(home: home)?.path == tools.path)
    }

    @Test func networkDenialAfterClipboardDenialUsesCurrentRecovery() async throws {
        let model = menu()
        model.choose(TestLink.endpoint)
        try await until { model.coordinator.state == .confirming }
        model.confirm(autoSync: true)
        board.canReadInBackground = false
        model.coordinator.poll()
        #expect(model.clipboardDenied)
        await link.denyDiscovery()
        model.coordinator.retry()
        try await until { model.coordinator.state == .blocked(.permission) }
        #expect(!model.clipboardDenied)
        #expect(Recovery(.permission, clipboardDenied: model.clipboardDenied).title.contains("网络"))
        await model.coordinator.quit()
    }

    @Test func adbPathRequiresExecutableAndCanBeReset() throws {
        let id = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: id))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
        let model = menu(defaults: defaults)
        model.open(.settings)
        model.open(.adb)
        model.adbPath = directory.path
        model.saveADBPath()
        let error = try #require(model.validationError)
        model.clearSensitiveInput()
        model.finishADBSelection(nil)
        #expect(model.page == .adb)
        #expect(model.adbPath == directory.path)
        #expect(model.validationError == error)
        let file = directory.appendingPathComponent("adb")
        try Data().write(to: file)
        model.finishADBSelection(file)
        #expect(model.adbPath == file.path)
        #expect(model.validationError == nil)
        #expect(defaults.string(forKey: "adbPath") == nil)
        model.saveADBPath()
        #expect(model.page == .adb)
        #expect(defaults.string(forKey: "adbPath") == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        model.saveADBPath()
        #expect(model.page == .settings)
        #expect(defaults.string(forKey: "adbPath") == file.path)
        model.open(.adb)
        #expect(model.adbPath == file.path)
        model.adbPath = ""
        model.saveADBPath()
        #expect(defaults.string(forKey: "adbPath") == nil)
    }

    @Test func failedPauseCannotHideBehindSettings() async throws {
        let model = menu()
        model.choose(TestLink.endpoint)
        try await until { model.coordinator.state == .confirming }
        model.confirm(autoSync: true)
        model.open(.settings)
        store.failSave = true
        model.setAutoSync(false)
        #expect(model.page == .home)
        #expect(model.coordinator.state == .blocked(.storage))
        #expect(store.saved == nil)
        board.changeCount += 1
        model.coordinator.poll()
        #expect(board.reads == 0)
        await model.coordinator.quit()
    }

    @Test func deviceHintsAndResultsAvoidExposingContentOrClaimingEarlySuccess() {
        #expect(MenuModel.identifierHint("sensitive1234") == "尾号 1234")
        #expect(MenuModel.identifierHint("abc") == nil)
        #expect(MenuModel.identifierHint(nil) == nil)
        let name = "Pixel 6"
        for result in [Delivery.waiting, .sending, .unknown, .skipped(.notText), .skipped(.tooLarge),
                       .skipped(.sensitive), .skipped(.empty)] {
            #expect(!Activity(result, name: name, enabled: true).title.contains("已同步"))
        }
        #expect(Activity(.sent(Date()), name: name, enabled: true).title == "已同步到 Pixel 6")
        #expect(Activity(.sent(Date()), name: name, enabled: false).title == "同步已关闭")
    }
}

private actor RejectedPair: PhoneLink {
    func discover() -> AsyncStream<[Candidate]> { AsyncStream { $0.finish() } }
    func pair(_ request: PairRequest) throws { throw Problem.pairing }
    func connect(_ endpoint: Endpoint, expectedID: String?) throws -> Session { throw Problem.network }
    func write(_ frame: TextFrame, in session: Session) throws -> Ack { throw Problem.write }
    func close(_ session: Session) {}
    func shutdown() {}
}
