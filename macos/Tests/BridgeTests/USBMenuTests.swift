import AppKit
import SwiftUI
import Testing
@testable import BridgeCore
@testable import DropBridgeMac

private struct MenuLink: PhoneLink {
    let wireless = TestLink()
    let devices: [USBDevice]
    var scanError: Problem?
    var connectionError: Problem?

    func usbDevices() async throws -> [USBDevice] {
        if let scanError { throw scanError }
        return devices
    }

    func connectUSB(_ device: USBDevice, expectedID: String?) async throws -> Session {
        if let connectionError { throw connectionError }
        return await wireless.connect(TestLink.endpoint, expectedID: expectedID)
    }

    func discover() async -> AsyncStream<[Candidate]> { await wireless.discover() }
    func pair(_ request: PairRequest) {}
    func connect(_ endpoint: Endpoint, expectedID: String?) async -> Session {
        await wireless.connect(endpoint, expectedID: expectedID)
    }
    func write(_ frame: TextFrame, in session: Session) throws -> Ack { throw Problem.write }
    func close(_ session: Session) async { await wireless.close(session) }
    func shutdown() async { await wireless.shutdown() }
}

@MainActor
struct USBMenuTests {
    private let phone = USBDevice(serial: "phone", label: "Pixel 6", state: .authorized)
    private let other = USBDevice(serial: "other", label: "Pixel 6", state: .authorized)
    private let pending = USBDevice(serial: "phone", label: "Android", state: .unauthorized)
    private let offline = USBDevice(serial: "phone", label: "Android", state: .offline)
    private let source = TestSource()
    private let store = TestStore()

    private func menu(_ link: MenuLink) -> MenuModel {
        let coordinator = Coordinator(link: link, source: source, store: store,
                                      automaticTimers: false, usbScanInterval: .milliseconds(15))
        coordinator.launch()
        return MenuModel(coordinator: coordinator)
    }

    private func until(_ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while !condition() {
            guard ContinuousClock.now < limit else { throw Problem.timeout }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func discoveryDistinguishesTargetFromAnotherPhoneWithSameModel() {
        #expect(USBDiscovery(devices: [], expectedID: nil) == .waiting)
        #expect(USBDiscovery(devices: [other, pending], expectedID: nil) == .choose)
        #expect(USBDiscovery(devices: [other, pending], expectedID: phone.serial) == .unauthorized)
        #expect(USBDiscovery(devices: [other, offline], expectedID: phone.serial) == .offline)
        #expect(USBDiscovery(devices: [other], expectedID: phone.serial) == .mismatch)
        #expect(USBDiscovery(devices: [other, phone], expectedID: phone.serial) == .verifying)
    }

    @Test func consentAndModeChangesNeverImplyEnablingSync() async throws {
        let model = menu(MenuLink(devices: [phone]))
        let coordinator = model.coordinator
        model.searchUSB()
        try await until { model.usbDiscovery == .choose }
        #expect(model.menuBarTitle.contains("选择 USB 设备"))
        model.chooseUSB(pending)
        model.chooseUSB(other)
        #expect(coordinator.state == .searching)
        model.chooseUSB(phone)
        try await until { coordinator.state == .confirming }
        #expect(model.menuBarTitle.contains("USB"))
        #expect(store.saved == nil)
        model.confirm(autoSync: false)
        #expect(coordinator.connectionMode == .automatic)
        model.open(.settings)
        for mode in [ConnectionMode.usb, .wifi, .automatic] {
            model.setConnectionMode(mode)
            #expect(model.page == .settings)
            #expect(store.saved?.mode == mode)
            #expect(store.saved?.autoSync == false)
            #expect(coordinator.state == .disabled)
            #expect(model.menuBarTitle.contains(mode.title))
            #expect(!model.menuBarTitle.contains("已连接"))
        }
        #expect(source.reads == 0)
        model.setAutoSync(true)
        try await until { coordinator.state == .ready }
        #expect(model.statusTitle == "USB 已连接")
        model.setConnectionMode(.wifi)
        try await until { coordinator.state == .ready && coordinator.channel == .wifi }
        #expect(model.statusTitle == "Wi-Fi 已连接")
        #expect(model.page == .settings)
        #expect(!model.quickShare.enabled)
        await coordinator.quit()
    }

    @Test func failedModeSaveSurfacesErrorWithoutRestarting() async {
        store.saved = BridgeCore.Binding(deviceID: phone.serial, label: phone.label, autoSync: false)
        let model = menu(MenuLink(devices: [phone]))
        model.open(.settings)
        store.failSave = true
        model.setConnectionMode(.usb)
        #expect(model.page == .home)
        #expect(model.coordinator.state == .blocked(.storage))
        #expect(source.reads == 0)
        await model.coordinator.quit()
    }

    @Test func usbRecoveryKeepsExplicitSelectionAndManualWiFiStillWorks() async throws {
        let model = menu(MenuLink(devices: [phone], connectionError: .authorization))
        let coordinator = model.coordinator
        model.searchUSB()
        try await until { model.usbDiscovery == .choose }
        model.chooseUSB(phone)
        try await until { coordinator.state == .blocked(.authorization) }
        #expect(!model.showWirelessOptions)
        #expect(model.statusTitle.contains("USB 调试授权"))
        model.retryConnection()
        try await until { model.usbDiscovery == .choose }
        #expect(coordinator.channel == .usb)
        model.back()
        #expect(model.showWirelessOptions)
        model.open(.manual)
        model.connectionAddress = "192.168.1.7:35000"
        model.submitAddress()
        try await until { coordinator.state == .confirming }
        #expect(coordinator.channel == .wifi)
        #expect(source.reads == 0)
        await coordinator.quit()
    }

    @Test func automaticModeReportsPendingAuthorizationWhileWirelessRemainsAvailable() async throws {
        store.saved = BridgeCore.Binding(deviceID: phone.serial, label: phone.label, autoSync: true)
        let link = MenuLink(devices: [pending])
        let model = menu(link)
        let coordinator = model.coordinator
        try await until { coordinator.state == .ready && model.usbNotice != nil }
        #expect(model.menuBarTitle.contains("Wi-Fi 已连接"))
        #expect(model.usbNotice?.contains("允许") == true)
        await link.wireless.signal(.disconnected(.network))
        try await until { coordinator.state == .interrupted && model.usbNotice != nil }
        #expect(model.statusTitle == "Wi-Fi 已断开")
        #expect(model.showWirelessOptions)
        model.setConnectionMode(.usb)
        try await until { model.usbDiscovery == .unauthorized }
        #expect(model.usbNotice == nil)
        #expect(!model.showWirelessOptions)
        #expect(model.statusTitle == "等待 USB 调试授权")
        await coordinator.quit()
    }

    @Test func missingADBAndUSBFailuresNeverPointToWiFiPairing() async throws {
        let model = menu(MenuLink(devices: [], scanError: .missingADB))
        model.searchUSB()
        try await until { model.needsADB }
        #expect(!model.showWirelessOptions)
        for issue in [Problem.network, .authorization, .permission, .notFound, .identity, .timeout] {
            let message = Recovery(issue, clipboardDenied: false, channel: .usb)
            #expect(!message.explanation.contains("无线"))
            #expect(!message.explanation.contains("Wi-Fi"))
            #expect(!message.explanation.contains("配对码"))
        }
        #expect(Recovery(.permission, clipboardDenied: true, channel: .usb).title.contains("剪贴板"))
        await model.coordinator.quit()
    }

    @Test func persistentUSBFailureDoesNotClaimWirelessSuccessDuringReconnection() async throws {
        store.saved = BridgeCore.Binding(deviceID: phone.serial, label: phone.label, autoSync: true)
        let link = MenuLink(devices: [phone], connectionError: .incompatible)
        let model = menu(link)
        let coordinator = model.coordinator
        try await until { coordinator.state == .ready && coordinator.usbProblem == .incompatible }
        #expect(model.statusTitle == "Wi-Fi 已连接")
        #expect(model.usbNotice?.contains("不兼容") == true)
        await link.wireless.signal(.disconnected(.network))
        try await until { coordinator.state == .interrupted && model.usbNotice != nil }
        #expect(!model.menuBarTitle.contains("已连接"))
        #expect(model.usbNotice?.contains("Wi-Fi") == false)
        await coordinator.quit()
    }

    @Test func segmentedControlFitsMenuAndUSBRowsUseAvailableWidth() async throws {
        let longLabel = USBDevice(serial: "another", label: String(repeating: "Pixel 6 ", count: 20), state: .offline)
        let model = menu(MenuLink(devices: [phone, longLabel]))
        let panel = ConnectionView(model: model, icon: MenuBarIcon.makeImage(), chooseADB: {}, close: {}, resize: { _ in })
        let picker = NSHostingView(rootView: panel.modePicker.fixedSize())
        #expect(picker.fittingSize.width > 0)
        #expect(picker.fittingSize.width <= 324 - 2 * 18)
        model.searchUSB()
        try await until { model.usbDiscovery == .choose }
        let sheet = NSHostingView(rootView: panel.usbSearch.frame(width: 324).fixedSize(horizontal: false, vertical: true))
        #expect(sheet.fittingSize.width == 324)
        #expect(sheet.fittingSize.height > 150)
        #expect(sheet.fittingSize.height < 500)
        await model.coordinator.quit()
    }

    @Test func devicePanelKeepsBothActionsVisibleAcrossConnectionStates() async throws {
        store.saved = BridgeCore.Binding(deviceID: phone.serial, label: phone.label, autoSync: true)
        let link = MenuLink(devices: [phone])
        let model = menu(link)
        let coordinator = model.coordinator
        let panel = ConnectionView(model: model, icon: MenuBarIcon.makeImage(), chooseADB: {}, close: {}, resize: { _ in })

        func checkSize() async {
            #expect(model.showsDevicePanel)
            for appearance in [ColorScheme.dark, .light] {
                let view = NSHostingView(rootView: panel.panelContent.environment(\.colorScheme, appearance))
                let size = view.fittingSize
                #expect(size.width == 324)
                #expect(size.height.rounded(.up) == 296)
                // Give outstanding transport callbacks a turn between AppKit layouts.
                await Task.yield()
            }
        }

        try await until { coordinator.state == .ready }
        #expect(model.deviceStatus == "USB 已连接")
        #expect(model.clipboardStatus == "等待复制新文本")
        await checkSize()
        await link.wireless.signal(.locked(true))
        try await until { coordinator.state == .locked }
        #expect(model.deviceStatus.contains("已锁定"))
        #expect(model.clipboardStatus.contains("解锁"))
        await checkSize()
        model.setConnectionMode(.wifi)
        try await until { coordinator.state == .ready && coordinator.channel == .wifi }
        #expect(model.deviceStatus == "Wi-Fi 已连接")
        await link.wireless.signal(.disconnected(.network))
        try await until { coordinator.state == .interrupted }
        #expect(model.clipboardStatus.contains("重连"))
        await checkSize()
        model.setAutoSync(false)
        model.setConnectionMode(.usb)
        #expect(model.deviceStatus == "同步已关闭")
        #expect(model.clipboardStatus.contains("已停止读取"))
        await checkSize()
        model.open(.quickShare)
        #expect(model.page == .quickShare && !model.quickShare.enabled)
        model.back()
        #expect(coordinator.state == .disabled && model.page == .home)
        #expect(source.reads == 0)
        await coordinator.quit()
    }

    @Test func devicePanelLeavesSetupAndRecoveryActionsReachable() async throws {
        let model = menu(MenuLink(devices: [phone], connectionError: .authorization))
        #expect(!model.showsDevicePanel)
        model.searchUSB()
        try await until { model.usbDiscovery == .choose }
        #expect(!model.showsDevicePanel)
        model.chooseUSB(phone)
        try await until { model.coordinator.state == .blocked(.authorization) }
        #expect(!model.showsDevicePanel)
        await model.coordinator.quit()

        store.saved = BridgeCore.Binding(deviceID: phone.serial, label: phone.label, autoSync: true, mode: .usb)
        let waiting = menu(MenuLink(devices: [pending]))
        try await until { waiting.usbDiscovery == .unauthorized }
        #expect(waiting.showsDevicePanel && waiting.deviceNotice?.contains("USB 调试") == true)
        waiting.setAutoSync(false)
        #expect(waiting.deviceNotice == nil)
        await waiting.coordinator.quit()

        let unavailable = menu(MenuLink(devices: [], scanError: .missingADB))
        unavailable.setAutoSync(true)
        try await until { unavailable.needsADB }
        #expect(!unavailable.showsDevicePanel)
        #expect(source.reads == 0)
        await unavailable.coordinator.quit()
    }

    @Test func actionableUSBBannersFollowPriorityAndBindFlowRestoresActive() async throws {
        let pixel = BridgeCore.Binding(deviceID: phone.serial, label: "Pixel 6", autoSync: true)
        let redmiBound = BridgeCore.Binding(deviceID: "21e728130807", label: "Redmi 8A", autoSync: false,
                                            mode: .usb, supportsWireless: false)
        let redmiAuth = USBDevice(serial: "21e728130807", label: "Redmi 8A", state: .authorized)
        let redmiUnauth = USBDevice(serial: "21e728130807", label: "Redmi 8A", state: .unauthorized)
        let redmiOffline = USBDevice(serial: "21e728130807", label: "Redmi 8A", state: .offline)
        let newAuth = USBDevice(serial: "new0807", label: "Redmi Note", state: .authorized)
        let newUnauth = USBDevice(serial: "new0807", label: "Android", state: .unauthorized)
        let newOffline = USBDevice(serial: "new0807", label: "Android", state: .offline)

        // Priority 2: bound authorized wins over unbound authorized.
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel, redmiBound])
        let boundModel = menu(MenuLink(devices: [newAuth, redmiAuth]))
        try await until { boundModel.coordinator.state == .ready && !boundModel.coordinator.usbDevices.isEmpty }
        #expect(boundModel.deviceBanner == DeviceBanner(
            message: "已接入 Redmi 8A", symbol: "cable.connector", style: .neutral,
            action: .switchDevice(redmiBound.deviceID), deviceName: "Redmi 8A"
        ))
        boundModel.performBannerAction(.switchDevice(redmiBound.deviceID))
        #expect(boundModel.coordinator.activeDeviceID == redmiBound.deviceID)
        #expect(boundModel.coordinator.state == .disabled)
        await boundModel.coordinator.quit()

        // Priority 2: bound unauthorized / offline have no switch button.
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel, redmiBound])
        let boundUnauthModel = menu(MenuLink(devices: [redmiUnauth]))
        try await until { boundUnauthModel.coordinator.state == .ready && !boundUnauthModel.coordinator.usbDevices.isEmpty }
        #expect(boundUnauthModel.deviceBanner?.message == "已接入 Redmi 8A，请在手机上允许 USB 调试")
        #expect(boundUnauthModel.deviceBanner?.action == nil)
        await boundUnauthModel.coordinator.quit()

        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel, redmiBound])
        let boundOfflineModel = menu(MenuLink(devices: [redmiOffline]))
        try await until { boundOfflineModel.coordinator.state == .ready && !boundOfflineModel.coordinator.usbDevices.isEmpty }
        #expect(boundOfflineModel.deviceBanner?.message == "Redmi 8A USB 离线，请重新插拔数据线")
        #expect(boundOfflineModel.deviceBanner?.action == nil)
        await boundOfflineModel.coordinator.quit()

        // Priority 3: unbound authorized / unauthorized / offline.
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel])
        let unboundAuthModel = menu(MenuLink(devices: [newAuth]))
        try await until { unboundAuthModel.coordinator.state == .ready && !unboundAuthModel.coordinator.usbDevices.isEmpty }
        #expect(unboundAuthModel.deviceBanner == DeviceBanner(
            message: "发现新 USB 设备 Redmi Note", symbol: "exclamationmark.circle", style: .caution,
            action: .bindUSB(newAuth), deviceName: "Redmi Note"
        ))
        unboundAuthModel.performBannerAction(.bindUSB(newAuth))
        #expect(unboundAuthModel.coordinator.addingDevice)
        #expect(!unboundAuthModel.showsDevicePanel)
        #expect(unboundAuthModel.coordinator.channel == .usb)
        unboundAuthModel.back()
        #expect(!unboundAuthModel.coordinator.addingDevice)
        #expect(unboundAuthModel.coordinator.activeDeviceID == pixel.deviceID)
        // Pitfall #3: when addingDevice is true, usbDiscovery uses expectedID: nil.
        unboundAuthModel.performBannerAction(.addUSB)
        try await until { !unboundAuthModel.coordinator.usbDevices.isEmpty }
        #expect(unboundAuthModel.usbDiscovery == .choose)
        unboundAuthModel.back()
        await unboundAuthModel.coordinator.quit()

        let unboundUnauthModel = menu(MenuLink(devices: [newUnauth]))
        try await until { unboundUnauthModel.coordinator.state == .ready && !unboundUnauthModel.coordinator.usbDevices.isEmpty }
        #expect(unboundUnauthModel.deviceBanner == DeviceBanner(
            message: "发现新 USB 设备，允许调试后可绑定", symbol: "exclamationmark.circle", style: .caution,
            action: .addUSB, deviceName: nil
        ))
        await unboundUnauthModel.coordinator.quit()

        let unboundOfflineModel = menu(MenuLink(devices: [newOffline]))
        try await until { unboundOfflineModel.coordinator.state == .ready && !unboundOfflineModel.coordinator.usbDevices.isEmpty }
        #expect(unboundOfflineModel.deviceBanner?.message == "发现离线 USB 设备，请重新插拔数据线")
        #expect(unboundOfflineModel.deviceBanner?.action == nil)
        await unboundOfflineModel.coordinator.quit()

        // Priority 1: active device USB problem wins over unbound device.
        let problemModel = menu(MenuLink(devices: [pending, newAuth]))
        try await until { problemModel.coordinator.state == .ready && !problemModel.coordinator.usbDevices.isEmpty }
        #expect(problemModel.deviceBanner?.action == nil)
        #expect(problemModel.deviceBanner?.message.contains("允许") == true)
        await problemModel.coordinator.quit()

        // P2-5: unbound authorized beats offline/unauthorized bound; unbound unauthorized beats bound unauthorized/offline.
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel, redmiBound])
        let unboundOverOffline = menu(MenuLink(devices: [redmiOffline, newAuth]))
        try await until { unboundOverOffline.coordinator.state == .ready && !unboundOverOffline.coordinator.usbDevices.isEmpty }
        #expect(unboundOverOffline.deviceBanner?.action == .bindUSB(newAuth))
        await unboundOverOffline.coordinator.quit()

        let unauthUnboundOverBound = menu(MenuLink(devices: [redmiUnauth, newUnauth]))
        try await until { unauthUnboundOverBound.coordinator.state == .ready && !unauthUnboundOverBound.coordinator.usbDevices.isEmpty }
        #expect(unauthUnboundOverBound.deviceBanner?.action == .addUSB)
        #expect(unauthUnboundOverBound.usbNotice == "已接入其他 USB 设备，可在首页切换或绑定。")
        await unauthUnboundOverBound.coordinator.quit()
    }

    @Test func activeUSBOnlyMismatchShowsActionableBannerAndWaitingStatus() async throws {
        let redmi = BridgeCore.Binding(deviceID: "21e728130807", label: "Redmi 8A", autoSync: true,
                                       mode: .usb, supportsWireless: false)
        let pixelBound = BridgeCore.Binding(deviceID: phone.serial, label: "Pixel 6", autoSync: false)
        let unboundPhone = USBDevice(serial: "new0807", label: "Pixel 8", state: .authorized)

        // Bound other phone attached while active USB-only device is unplugged.
        store.savedSet = BindingSet(activeDeviceID: redmi.deviceID, devices: [redmi, pixelBound])
        let boundModel = menu(MenuLink(devices: [phone]))
        try await until { boundModel.coordinator.state == .searching && !boundModel.coordinator.usbDevices.isEmpty }
        #expect(boundModel.statusTitle == "等待 USB 连接")
        #expect(boundModel.deviceBanner == DeviceBanner(
            message: "已接入 Pixel 6", symbol: "cable.connector", style: .neutral,
            action: .switchDevice(pixelBound.deviceID), deviceName: "Pixel 6"
        ))
        await boundModel.coordinator.quit()

        // Unbound new phone attached while active USB-only device is unplugged.
        store.savedSet = BindingSet(activeDeviceID: redmi.deviceID, devices: [redmi])
        let unboundModel = menu(MenuLink(devices: [unboundPhone]))
        try await until { unboundModel.coordinator.state == .searching && !unboundModel.coordinator.usbDevices.isEmpty }
        #expect(unboundModel.statusTitle == "等待 USB 连接")
        #expect(unboundModel.deviceBanner == DeviceBanner(
            message: "发现新 USB 设备 Pixel 8", symbol: "exclamationmark.circle", style: .caution,
            action: .bindUSB(unboundPhone), deviceName: "Pixel 8"
        ))
        await unboundModel.coordinator.quit()
    }

    @Test func addingUSBPrioritizesUnauthorizedUnboundOverAlreadyBoundPhone() async throws {
        let pixel = BridgeCore.Binding(deviceID: phone.serial, label: "Pixel 6", autoSync: false)
        let newUnauth = USBDevice(serial: "new0807", label: "Android", state: .unauthorized)
        store.savedSet = BindingSet(activeDeviceID: pixel.deviceID, devices: [pixel])
        let model = menu(MenuLink(devices: [phone, newUnauth]))
        model.beginAddingDevice(via: .usb)
        try await until { model.coordinator.usbDevices.count == 2 }
        #expect(model.usbDiscovery == .unauthorized)
        await model.coordinator.quit()
    }

    @Test func panelOpenRefreshesUSBWithoutScanningWhenClosed() async throws {
        actor CountingUSBLink: PhoneLink {
            let wireless = TestLink()
            var scans = 0
            let devices: [USBDevice]
            init(devices: [USBDevice]) { self.devices = devices }
            func count() -> Int { scans }
            func usbDevices() async -> [USBDevice] {
                scans += 1
                return devices
            }
            func connectUSB(_ device: USBDevice, expectedID: String?) async -> Session {
                await wireless.connect(TestLink.endpoint, expectedID: expectedID)
            }
            func discover() async -> AsyncStream<[Candidate]> { await wireless.discover() }
            func pair(_ request: PairRequest) {}
            func connect(_ endpoint: Endpoint, expectedID: String?) async -> Session {
                await wireless.connect(endpoint, expectedID: expectedID)
            }
            func write(_ frame: TextFrame, in session: Session) throws -> Ack { throw Problem.write }
            func close(_ session: Session) async { await wireless.close(session) }
            func shutdown() async { await wireless.shutdown() }
        }

        let redmiAuth = USBDevice(serial: "21e728130807", label: "Redmi 8A", state: .authorized)
        store.savedSet = BindingSet(
            activeDeviceID: phone.serial,
            devices: [BridgeCore.Binding(deviceID: phone.serial, label: "Pixel 6", autoSync: false)]
        )
        let link = CountingUSBLink(devices: [redmiAuth])
        let coordinator = Coordinator(link: link, source: source, store: store, automaticTimers: false)
        coordinator.launch()
        let model = MenuModel(coordinator: coordinator)

        // Closed panel: zero passive scans.
        #expect(await link.count() == 0)
        #expect(model.deviceBanner == nil)

        // Opening panel triggers one passive scan and surfaces the banner.
        model.panelDidOpen()
        try await until { model.deviceBanner != nil }
        let afterOpen = await link.count()
        #expect(afterOpen == 1)

        // Pausing while open refreshes immediately.
        model.setAutoSync(false)
        try await until { !model.coordinator.usbDevices.isEmpty }
        let afterPauseOpen = await link.count()
        #expect(afterPauseOpen >= 2)

        // Returning from addingDevice while open also refreshes the USB banner.
        model.beginAddingDevice()
        model.back()
        try await until { !model.coordinator.usbDevices.isEmpty }
        let afterBackOpen = await link.count()
        #expect(afterBackOpen > afterPauseOpen)

        // Closing suppresses future passive scans deterministically (no sleep).
        model.panelDidClose()
        model.setAutoSync(false)
        await Task.yield()
        #expect(coordinator.usbRefresh == nil)
        #expect(coordinator.usbObserver == nil)
        #expect(await link.count() == afterBackOpen)
        await coordinator.quit()
    }

    @Test func android10ModeLockConsentCopyAndSettingsWidth() async throws {
        let pixel = BridgeCore.Binding(deviceID: phone.serial, label: "Pixel 6", autoSync: true)
        let redmi = BridgeCore.Binding(deviceID: "21e728130807",
                                       label: "Xiaomi Redmi 8A Long Device Name",
                                       autoSync: false, mode: .usb, supportsWireless: false)
        store.savedSet = BindingSet(activeDeviceID: redmi.deviceID, devices: [pixel, redmi])
        let model = menu(MenuLink(devices: []))
        #expect(!model.showWirelessOptions)
        #expect(model.connectionModeHint == "Android 10 仅支持 USB 调试。")
        model.setConnectionMode(.wifi)
        model.setConnectionMode(.automatic)
        #expect(model.coordinator.connectionMode == .usb)

        let consentOn = ConsentCopy(proposed: redmi, addingDevice: true, original: pixel)
        #expect(consentOn.channelNote == "此设备为 Android 10，将通过 USB 调试同步。")
        #expect(consentOn.returnNote == "Pixel 6 的同步已暂停，返回后恢复。")
        var pixelOff = pixel
        pixelOff.autoSync = false
        let consentOff = ConsentCopy(proposed: redmi, addingDevice: true, original: pixelOff)
        #expect(consentOff.returnNote == "返回后，Pixel 6 的同步仍会保持关闭。")

        let panel = ConnectionView(model: model, icon: MenuBarIcon.makeImage(), chooseADB: {}, close: {}, resize: { _ in })
        let locked = NSHostingView(rootView: panel.modePicker.fixedSize())
        #expect(locked.fittingSize.width > 0)
        #expect(locked.fittingSize.width <= 324 - 2 * 18)

        let forgetLabel = NSHostingView(rootView: panel.forgetButtonLabel().fixedSize())
        #expect(forgetLabel.fittingSize.width >= 44)
        #expect(forgetLabel.fittingSize.height >= 32)

        let settingsView = NSHostingView(rootView: panel.settings.frame(maxWidth: 324).fixedSize(horizontal: false, vertical: true))
        #expect(settingsView.fittingSize.width <= 324)
        #expect(settingsView.fittingSize.height > 200)
        await model.coordinator.quit()
    }
}
