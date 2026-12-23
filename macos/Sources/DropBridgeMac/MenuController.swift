import AppKit
import BridgeCore
import Observation
import SwiftUI

@MainActor final class MenuController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: MenuModel
    private let popover = NSPopover()
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var adbPicker: NSOpenPanel?
    private var terminating = false

    init(model: MenuModel) {
        self.model = model
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installShortcuts()
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        let panel = ConnectionView(model: model, icon: appIcon, chooseADB: { [weak self] in
            self?.chooseADB()
        }, close: { [weak self] in
            self?.popover.performClose(nil)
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
        let state = withObservationTracking {
            model.coordinator.state
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeStatus() }
        }
        let title = "DropBridge，" + state.statusTitle
        let image = NSImage(systemSymbolName: state.statusSymbol, accessibilityDescription: title)
            ?? NSImage(systemSymbolName: "clipboard", accessibilityDescription: title)
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.setAccessibilityLabel(title)
        statusItem.button?.toolTip = title
    }

    @objc private func togglePanel() {
        if popover.isShown { popover.performClose(nil) }
        else { showPanel() }
    }

    private func showPanel() {
        guard !terminating, let button = statusItem.button else { return }
        NSApp.activate()
        if let adbPicker {
            adbPicker.makeKeyAndOrderFront(nil)
            return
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

    func popoverDidClose(_ notification: Notification) {
        model.clearSensitiveInput()
    }

    @objc private func sleep(_ notification: Notification) {
        model.clearSensitiveInput()
        model.coordinator.sleep()
    }

    @objc private func wake(_ notification: Notification) {
        model.coordinator.wake()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        adbPicker?.cancel(nil)
        popover.close()
        Task {
            await model.coordinator.quit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
