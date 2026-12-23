import AppKit
import BridgeCore

@main
struct DropBridgeMain {
    @MainActor static func main() {
        let alert = NSAlert()
        alert.messageText = "DropBridge 组件尚未就绪"
        alert.runModal()
    }
}
