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
}
