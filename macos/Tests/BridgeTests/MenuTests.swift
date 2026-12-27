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

    @Test func duplicateModelsDisambiguateWithSerialSuffix() {
        let pixelA = Binding(deviceID: "serial4C19", label: "Pixel 6", autoSync: true)
        let pixelB = Binding(deviceID: "serial8F2A", label: "Pixel 6", autoSync: false)
        let redmi = Binding(deviceID: "21e728130807", label: "Redmi 8A", autoSync: false,
                            mode: .usb, supportsWireless: false)
        store.savedSet = BindingSet(activeDeviceID: pixelA.deviceID, devices: [pixelA, pixelB, redmi])
        let model = menu()
        #expect(model.hasDuplicateLabel(pixelA))
        #expect(model.hasDuplicateLabel(pixelB))
        #expect(!model.hasDuplicateLabel(redmi))
        #expect(model.displayName(for: pixelA) == "Pixel 6 · 尾号 4C19")
        #expect(model.displayName(for: pixelB) == "Pixel 6 · 尾号 8F2A")
        #expect(model.displayName(for: redmi) == "Redmi 8A")
    }

    @Test func switchingDevicesStopsOldSessionAndRespectsTargetAutoSync() async throws {
        let pixel = Binding(deviceID: "phone", label: "Pixel 6", autoSync: true)
        let redmi = Binding(deviceID: "21e728130807", label: "Redmi 8A", autoSync: false,
                            mode: .usb, supportsWireless: false)
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel, redmi])
        let model = menu()
        try await until { model.coordinator.state == .ready }
        model.open(.settings)
        model.switchDevice(to: redmi.deviceID)
        #expect(model.coordinator.activeDeviceID == redmi.deviceID)
        #expect(model.coordinator.state == .disabled)
        #expect(model.page == .settings)
        #expect(model.showWirelessOptions == false)
        #expect(board.reads == 0)
        // Tapping active device is a no-op and does not change state.
        model.switchDevice(to: redmi.deviceID)
        #expect(model.coordinator.state == .disabled)
        await model.coordinator.quit()
    }

    @Test func tappingActiveReadyDeviceIsATrueNoOp() async throws {
        let pixel = Binding(deviceID: "phone", label: "Pixel 6", autoSync: true)
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel])
        let model = menu()
        try await until { model.coordinator.state == .ready }
        let connectsBefore = await link.lifecycle.filter { $0 == "connect" }.count
        let closesBefore = await link.lifecycle.filter { $0 == "close" }.count
        model.switchDevice(to: pixel.deviceID)
        #expect(model.coordinator.state == .ready)
        #expect(await link.lifecycle.filter { $0 == "connect" }.count == connectsBefore)
        #expect(await link.lifecycle.filter { $0 == "close" }.count == closesBefore)
        await model.coordinator.quit()
    }

    @Test func addingDeviceFromAndroid10AllowsWirelessAndBackRestoresLosslessly() async throws {
        let redmi = Binding(deviceID: "21e728130807", label: "Redmi 8A", autoSync: true,
                            mode: .usb, supportsWireless: false)
        store.savedSet = BindingSet(activeDeviceID: redmi.deviceID, devices: [redmi])
        let model = menu()
        #expect(model.showsDevicePanel)
        #expect(!model.showWirelessOptions)

        model.beginAddingDevice()
        #expect(model.coordinator.addingDevice)
        #expect(!model.showsDevicePanel)
        #expect(model.showWirelessOptions)
        #expect(model.menuBarTitle.contains("正在绑定新设备"))
        #expect(!model.menuBarTitle.contains("未绑定手机"))
        model.back()
        #expect(!model.coordinator.addingDevice)
        #expect(model.coordinator.activeDeviceID == redmi.deviceID)
        #expect(model.showsDevicePanel)
        #expect(!model.showWirelessOptions)

        model.beginAddingDevice(via: .wifi)
        #expect(model.coordinator.addingDevice)
        #expect(model.showWirelessOptions)
        try await until { !model.coordinator.candidates.isEmpty }
        model.back()
        #expect(!model.coordinator.addingDevice)
        #expect(model.coordinator.activeDeviceID == redmi.deviceID)
        await model.coordinator.quit()
    }

    @Test func cancelConnectionClearsPairingFlagAndRestoresActiveDevice() async throws {
        let pixel = Binding(deviceID: "phone", label: "Pixel 6", autoSync: true)
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel])
        let model = menu()
        try await until { model.coordinator.state == .ready }
        model.beginAddingDevice(via: .wifi)
        model.open(.pair)
        model.pairingAddress = "192.168.1.7:37000"
        model.code = "000123"
        model.submitPairing()
        #expect(model.pairing)
        model.cancelConnection()
        #expect(!model.pairing)
        #expect(!model.coordinator.addingDevice)
        #expect(model.coordinator.activeDeviceID == pixel.deviceID)
        await model.coordinator.quit()
    }

    @Test func duplicateModelsDisambiguatedInForgetAndConsentCopy() {
        let pixelA = Binding(deviceID: "serial4C19", label: "Pixel 6", autoSync: true)
        let pixelB = Binding(deviceID: "serial8F2A", label: "Pixel 6", autoSync: false)
        store.savedSet = BindingSet(activeDeviceID: pixelA.deviceID, devices: [pixelA, pixelB])
        let model = menu()

        let nonActive = ForgetCopy(target: pixelB, active: pixelA, fallback: nil,
                                   displayName: model.displayName(for:))
        #expect(nonActive.title == "忘记 Pixel 6 · 尾号 8F2A？")
        #expect(nonActive.impact == "将移除此设备的绑定记录，不会中断当前 Pixel 6 · 尾号 4C19 的同步。")

        let activeFallback = ForgetCopy(target: pixelA, active: pixelA, fallback: pixelB,
                                        displayName: model.displayName(for:))
        #expect(activeFallback.title == "忘记 Pixel 6 · 尾号 4C19？")
        #expect(activeFallback.impact == "将清除此设备的连接记录并切换到 Pixel 6 · 尾号 8F2A，保持其原有同步开关状态。")

        let consent = ConsentCopy(proposed: nil, addingDevice: true, original: pixelA,
                                  displayName: model.displayName(for:))
        #expect(consent.returnNote == "Pixel 6 · 尾号 4C19 的同步已暂停，返回后恢复。")
    }

    @Test func forgetConfirmationCopyCoversAllThreeCasesAndRoutesCorrectly() async throws {
        let pixel = Binding(deviceID: "phone", label: "Pixel 6", autoSync: true)
        let redmi = Binding(deviceID: "21e728130807", label: "Redmi 8A", autoSync: false,
                            mode: .usb, supportsWireless: false)
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel, redmi])
        let model = menu()
        try await until { model.coordinator.state == .ready }

        // Non-active while active autoSync is on.
        let nonActiveOn = ForgetCopy(target: redmi, active: pixel, fallback: nil)
        #expect(nonActiveOn.title == "忘记 Redmi 8A？")
        #expect(nonActiveOn.impact == "将移除此设备的绑定记录，不会中断当前 Pixel 6 的同步。")
        #expect(nonActiveOn.revocation == "如需撤销调试授权，请在手机的「开发者选项」中操作。")

        // Non-active while active autoSync is off.
        var pixelOff = pixel
        pixelOff.autoSync = false
        let nonActiveOff = ForgetCopy(target: redmi, active: pixelOff, fallback: nil)
        #expect(nonActiveOff.impact == "将移除此设备的绑定记录，Pixel 6 的同步仍会保持关闭。")

        // Active with fallback.
        let activeWithFallback = ForgetCopy(target: pixel, active: pixel, fallback: redmi)
        #expect(activeWithFallback.title == "忘记 Pixel 6？")
        #expect(activeWithFallback.impact == "将清除此设备的连接记录并切换到 Redmi 8A，保持其原有同步开关状态。")

        // Last device.
        let lastDevice = ForgetCopy(target: redmi, active: redmi, fallback: nil)
        #expect(lastDevice.impact == "将清除此设备的连接记录和同步偏好，返回首次绑定页。")

        // Actual forget of non-active returns to .settings and keeps active running.
        model.open(.settings)
        model.openForget(deviceID: redmi.deviceID)
        #expect(model.forgetTarget?.deviceID == redmi.deviceID)
        model.forget()
        #expect(model.page == .settings)
        #expect(model.coordinator.bindings.count == 1)
        #expect(model.coordinator.activeDeviceID == pixel.deviceID)
        #expect(model.coordinator.state == .ready)

        // Forget last device returns to .home / .unbound.
        model.openForget(deviceID: pixel.deviceID)
        model.forget()
        #expect(model.page == .home)
        #expect(model.coordinator.state == .unbound)
        #expect(model.coordinator.bindings.isEmpty)
        await model.coordinator.quit()
    }

    @Test func forgetActiveWithFallbackSwitchesToRemainingDeviceOnHome() async throws {
        let pixel = Binding(deviceID: "phone", label: "Pixel 6", autoSync: true)
        let redmi = Binding(deviceID: "21e728130807", label: "Redmi 8A", autoSync: false,
                            mode: .usb, supportsWireless: false)
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel, redmi])
        let model = menu()
        try await until { model.coordinator.state == .ready }
        model.open(.settings)
        model.openForget(deviceID: pixel.deviceID)
        model.forget()
        #expect(model.page == .home)
        #expect(model.coordinator.activeDeviceID == redmi.deviceID)
        #expect(model.coordinator.state == .disabled)
        #expect(board.reads == 0)
        await model.coordinator.quit()
    }

    @Test func copyUpdatesRemoveHardcodedPixel6AndAndroid17() {
        let incompatible = Recovery(.incompatible, clipboardDenied: false)
        #expect(incompatible.explanation.contains("Android 10"))
        #expect(!incompatible.explanation.contains("Pixel 6"))
        #expect(!incompatible.explanation.contains("Android 17"))
        let identity = Recovery(.identity, clipboardDenied: false, channel: .wifi)
        #expect(identity.explanation.contains("连接设置"))
        #expect(!identity.explanation.contains("返回后操作"))
        #expect(!identity.explanation.contains("首页设备菜单"))
        let usbIdentity = Recovery(.identity, clipboardDenied: false, channel: .usb)
        #expect(usbIdentity.explanation.contains("连接设置"))
        #expect(!usbIdentity.explanation.contains("返回后操作"))
        #expect(!usbIdentity.explanation.contains("首页设备菜单"))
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
