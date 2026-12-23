import AppKit
import BridgeCore
import Observation
import SwiftUI

@MainActor final class MenuController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model: MenuModel
    private let popover = NSPopover()
    private lazy var statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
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
        let panel = ConnectionView(model: model, icon: appIcon, close: { [weak self] in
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
        guard !terminating, let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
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
        popover.close()
        Task {
            await model.coordinator.quit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
