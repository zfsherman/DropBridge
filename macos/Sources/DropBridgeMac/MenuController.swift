import AppKit
import BridgeCore
import Network
import Observation
import SwiftUI

@MainActor final class MenuController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: MenuModel
    private let popover = NSPopover()
    private var outsideClickMonitor: Any?
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var adbPicker: NSOpenPanel?
    private var sharePicker: NSOpenPanel?
    private var sharePanel: NSPanel?
    private var hideAlert: Task<Void, Never>?
    private let networkMonitor = NWPathMonitor()
    private let networkQueue = DispatchQueue(label: "DropBridge.NetworkMonitor")
    private var sawInitialNetworkPath = false
    private var terminating = false

    init(model: MenuModel) {
        self.model = model
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installShortcuts()
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.image = MenuBarIcon.makeImage()
        model.quickShare.requestFiles = { [weak self] peer in self?.chooseFiles(for: peer) }
        model.quickShare.refreshAlert = { [weak self] in self?.refreshAlert() }
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        let panel = ConnectionView(model: model, icon: appIcon, chooseADB: { [weak self] in
            self?.chooseADB()
        }, close: { [weak self] in
            self?.dismissPanel()
        }, resize: { [weak self] size in
            guard let self, popover.contentSize != size else { return }
            popover.contentSize = size
        })
        let host = NSHostingController(rootView: panel)
        host.sizingOptions = [.intrinsicContentSize, .preferredContentSize]
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(sleep(_:)), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(wake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        networkMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.sawInitialNetworkPath {
                    self.sawInitialNetworkPath = true
                    return
                }
                self.model.quickShare.networkChanged()
            }
        }
        networkMonitor.start(queue: networkQueue)
        model.coordinator.launch()
        observeStatus()
        if model.coordinator.binding == nil {
            // Wait for AppKit to finish placing the status item before anchoring the popover.
            DispatchQueue.main.async { [weak self] in self?.showPanel() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    private var appIcon: NSImage {
        let bundle = Bundle.main
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
           let url = bundle.url(forResource: name, withExtension: nil)
               ?? bundle.url(forResource: name, withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApp.applicationIconImage
    }

    // An accessory app has no default Edit menu. Keep standard text editing
    // shortcuts routed through the field editor, including in secure fields.
    private func installShortcuts() {
        let menu = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "退出 DropBridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: "DropBridge", action: nil, keyEquivalent: "").submenu = app
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = menu
    }

    private func observeStatus() {
        let title = withObservationTracking {
            model.menuBarTitle
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStatus() }
        }
        statusItem.button?.setAccessibilityLabel(title)
        statusItem.button?.toolTip = title
    }

    @objc private func togglePanel() {
        if popover.isShown { dismissPanel() }
        else { showPanel() }
    }

    func popoverDidShow(_ notification: Notification) {
        model.panelDidOpen()
        // A menu bar popover can be key while another app is already active.
        // In that case a click there won't cause another deactivation here.
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            self?.dismissPanel()
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        dismissPanel()
    }

    private func dismissPanel() {
        if popover.isShown { popover.performClose(nil) }
    }

    private func showPanel() {
        guard !terminating, let button = statusItem.button else { return }
        NSApp.activate()
        if let picker = adbPicker ?? sharePicker {
            picker.makeKeyAndOrderFront(nil)
            return
        }
        if sharePanel?.isVisible == true {
            sharePanel?.orderOut(nil)
            if model.page != .quickShare { model.open(.quickShare) }
        }
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    static func defaultADBDirectory(home: URL = .homeDirectory) -> URL? {
        let tools = home.appending(path: "Library/Android/sdk/platform-tools", directoryHint: .isDirectory)
        return (try? tools.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true ? tools : nil
    }

    private func chooseADB() {
        guard !terminating, adbPicker == nil, model.page == .adb else { return }
        let picker = NSOpenPanel()
        picker.title = "选择 Android SDK 中的 adb"
        picker.prompt = "选择"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.showsHiddenFiles = true
        if let tools = Self.defaultADBDirectory() { picker.directoryURL = tools }

        // A transient popover can't reliably host a sheet. Keep the draft in
        // the model and hand focus to a single independent picker until it ends.
        adbPicker = picker
        popover.close()
        NSApp.activate()
        picker.begin { [weak self] response in
            guard let self, let picker = adbPicker else { return }
            adbPicker = nil
            guard !terminating else { return }
            model.finishADBSelection(response == .OK ? picker.url : nil)
            // Let the picker finish handling Return or Escape before restoring focus.
            DispatchQueue.main.async { [weak self] in self?.showPanel() }
        }
    }

    private func chooseFiles(for peer: QuickPeer) {
        guard !terminating, sharePicker == nil, model.page == .quickShare else { return }
        let picker = NSOpenPanel()
        picker.title = "发送到 \(peer.name)"
        picker.prompt = "发送"
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        sharePicker = picker
        popover.close()
        NSApp.activate()
        picker.begin { [weak self] response in
            guard let self, let picker = sharePicker else { return }
            sharePicker = nil
            guard !terminating else { return }
            if response == .OK { model.quickShare.send(picker.urls, to: peer) }
            DispatchQueue.main.async { [weak self] in self?.showPanel() }
        }
    }

    // Present incoming requests without activating DropBridge or taking keyboard focus.
    private func refreshAlert() {
        hideAlert?.cancel()
        sharePanel?.orderOut(nil)
        sharePanel = nil
        guard !terminating, let item = model.quickShare.transfer, item.incoming,
              item.phase != .rejected, item.phase != .cancelled,
              !(popover.isShown && model.page == .quickShare),
              let screen = statusItem.button?.window?.screen ?? NSScreen.main else { return }
        let view = NSHostingView(rootView: QuickShareAlert(model: model.quickShare, icon: appIcon))
        let size = view.fittingSize
        let area = screen.visibleFrame
        var rect = NSRect(x: area.maxX - size.width - 16, y: area.maxY - size.height - 14,
                          width: size.width, height: size.height)
        if popover.isShown, let menu = popover.contentViewController?.view.window?.frame,
           menu.intersects(rect) {
            rect.origin.x = max(area.minX + 8, menu.minX - size.width - 12)
        }
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = view
        panel.orderFrontRegardless()
        sharePanel = panel
        if !item.isActive {
            hideAlert = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                self?.sharePanel?.orderOut(nil)
                self?.sharePanel = nil
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        model.panelDidClose()
        if model.quickShare.transfer?.phase == .offer { refreshAlert() }
    }

    @objc private func sleep(_ notification: Notification) {
        sharePicker?.cancel(nil)
        model.quickShare.sleep()
        model.clearSensitiveInput()
        model.coordinator.sleep()
    }

    @objc private func wake(_ notification: Notification) {
        model.quickShare.wake()
        model.coordinator.wake()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        networkMonitor.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        adbPicker?.cancel(nil)
        sharePicker?.cancel(nil)
        model.quickShare.setEnabled(false)
        popover.close()
        Task {
            await model.coordinator.quit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
