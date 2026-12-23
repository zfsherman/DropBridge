import AppKit
import BridgeCore

@main
struct DropBridgeMain {
    @MainActor static func main() {
        if AdbSupervisor.runIfNeeded() { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let source = PasteboardSource()
        let coordinator = Coordinator(link: WirelessLink(), source: source, store: FileBindingStore())
        let controller = MenuController(model: MenuModel(coordinator: coordinator))
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}
