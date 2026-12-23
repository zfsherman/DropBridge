import AppKit
import Observation

struct QuickPeer: Identifiable, Equatable, Decodable, Sendable {
    let id: String
    let name: String
}

struct QuickTransfer: Identifiable, Equatable {
    enum Phase { case offer, waiting, progress, finished, rejected, cancelled, failed }
    let id: String
    var phase: Phase
    let incoming: Bool
    let name: String
    var pin: String?
    var files: [String]
    var savedFileURLs: [URL] = []
    var total: UInt64
    var done: UInt64 = 0
    let kind: String
    var message: String?

    var isActive: Bool { phase == .offer || phase == .waiting || phase == .progress }
}

@MainActor @Observable final class QuickShareModel {
    private(set) var enabled = false
    private(set) var ready = false
    private(set) var peers: [QuickPeer] = []
    private(set) var transfer: QuickTransfer?
    private(set) var errorMessage: String?

    @ObservationIgnored var requestFiles: ((QuickPeer) -> Void)?
    @ObservationIgnored var refreshAlert: (() -> Void)?
    @ObservationIgnored private var session: (any QuickShareTransport)?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var receivedText: String?
    private let makeTransport: () -> any QuickShareTransport
    private let directory: URL
    private let offerTimeout: Duration

    init(directory: URL = URL.downloadsDirectory.appending(path: "DropBridge", directoryHint: .isDirectory),
         offerTimeout: Duration = .seconds(60),
         makeTransport: @escaping () -> any QuickShareTransport = { QuickShareProcess() }) {
        self.directory = directory
        self.offerTimeout = offerTimeout
        self.makeTransport = makeTransport
    }

    /// Visibility is deliberately scoped to this launch, independent of ADB pairing.
    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        errorMessage = nil
        if value { start() } else { stop() }
    }

    private func start() {
        let transport = makeTransport()
        session = transport
        do {
            try transport.start(directory: directory) { [weak self, weak transport] event in
                guard let self, let transport, session === transport else { return }
                if let event { handle(event) }
                else { failService("快速分享已停止，请重新开启。") }
            }
        } catch {
            failService("无法启动快速分享，请使用包含传输助手的完整应用。")
        }
    }

    private func failService(_ message: String) {
        setEnabled(false)
        errorMessage = message
    }

    private func stop() {
        let previous = session
        session = nil
        previous?.stop()
        ready = false
        peers = []
        update(nil)
    }

    func sleep() { stop() }
    func wake() { if enabled && session == nil { start() } }

    func networkChanged() {
        guard enabled, ready else { return }
        session?.send(QuickCommand(op: "announce"))
    }

    func chooseFiles(for peer: QuickPeer) {
        guard ready, peers.contains(peer), transfer == nil else { return }
        requestFiles?(peer)
    }

    func send(_ files: [URL], to peer: QuickPeer) {
        guard ready, transfer == nil, !files.isEmpty else { return }
        guard peers.contains(peer) else {
            errorMessage = "设备已离开，请让对方重新打开接收界面。"
            return
        }
        guard files.count <= 100, files.allSatisfy(\.isFileURL) else {
            errorMessage = "每次最多发送 100 个本地文件。"
            return
        }
        errorMessage = nil
        let id = UUID().uuidString
        update(QuickTransfer(id: id, phase: .waiting, incoming: false, name: peer.name,
                             files: files.map { Self.label($0.lastPathComponent) }, total: 0, kind: "files"))
        session?.send(QuickCommand(op: "send", id: id, peer: peer.id, files: files.map(\.path)))
    }

    func accept() {
        guard var item = transfer, item.phase == .offer, item.pin != nil else { return }
        item.phase = .progress
        update(item)
        session?.send(QuickCommand(op: "accept", id: item.id))
    }

    func reject() {
        guard var item = transfer, item.phase == .offer else { return }
        item.phase = .rejected
        update(item)
        session?.send(QuickCommand(op: "reject", id: item.id))
    }

    func cancel() {
        guard var item = transfer, item.phase == .waiting || item.phase == .progress else { return }
        item.phase = .cancelled
        update(item)
        session?.send(QuickCommand(op: "cancel", id: item.id))
    }

    func dismiss() {
        guard transfer?.isActive != true else { return }
        update(nil)
    }

    func reveal() {
        reveal(select: NSWorkspace.shared.activateFileViewerSelecting, openFolder: NSWorkspace.shared.open)
    }

    func reveal(select: ([URL]) -> Void, openFolder: (URL) -> Bool) {
        guard let item = transfer, item.incoming, item.kind == "files", item.phase == .finished else { return }
        let files = item.savedFileURLs.filter { url in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return attributes?[.type] as? FileAttributeType == .typeRegular
        }
        if !files.isEmpty {
            select(files)
        } else if !openFolder(directory) {
            errorMessage = "无法打开「下载」中的 DropBridge 文件夹。"
            return
        }
        errorMessage = nil
        dismiss()
    }

    private func savedFileURL(_ name: String) -> URL? {
        // Accept only a direct child of the inbox. Display labels can lose whitespace.
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
              !name.contains(":"), !name.utf8.contains(0) else { return nil }
        return directory.appending(component: name, directoryHint: .notDirectory)
    }

    func copyReceivedText() { copyReceivedText(to: .general) }

    func copyReceivedText(to board: NSPasteboard) {
        guard let receivedText, transfer?.phase == .finished else { return }
        let item = NSPasteboardItem()
        item.setString(receivedText, forType: .string)
        // PasteboardSource skips this marker, including when automatic sync is enabled.
        item.setString("", forType: .init("org.nspasteboard.AutoGeneratedType"))
        board.clearContents()
        if board.writeObjects([item]) { dismiss() }
        else { errorMessage = "无法写入剪贴板，请重试。" }
    }

    private static func label(_ value: String) -> String {
        let excluded = CharacterSet.controlCharacters.union(.newlines)
        let safe = value.unicodeScalars.filter { !excluded.contains($0) }
        return String(safe).trimmingCharacters(in: .whitespaces)
    }

    private static func validPin(_ pin: String?) -> Bool {
        guard let pin else { return false }
        return pin.utf8.count == 4 && pin.utf8.allSatisfy { (48...57).contains($0) }
    }

    private func handle(_ event: QuickEvent) {
        if event.type == "ready" { ready = true; return }
        if event.type == "error", event.id == nil {
            failService(event.message ?? "快速分享启动失败，请检查局域网权限后重试。")
            return
        }
        guard ready else { return }
        if event.type == "peers" {
            peers = (event.peers ?? []).map {
                let name = Self.label($0.name)
                return QuickPeer(id: $0.id, name: name.isEmpty ? "附近设备" : name)
            }
            return
        }
        guard let id = event.id, !id.isEmpty else { return }
        if event.type == "offer" {
            if transfer?.id == id { return }
            let files = event.files ?? []
            let kind = event.kind ?? "files"
            guard event.direction == "in", transfer?.isActive != true, Self.validPin(event.pin),
                  (kind == "files" && (1...100).contains(files.count)) || kind == "text" || kind == "url" else {
                session?.send(QuickCommand(op: "reject", id: id))
                return
            }
            errorMessage = nil
            let name = Self.label(event.name ?? "")
            update(QuickTransfer(id: id, phase: .offer, incoming: true,
                                 name: name.isEmpty ? "附近设备" : name, pin: event.pin,
                                 files: files.map(Self.label), total: event.total ?? 0, kind: kind))
            return
        }
        guard var item = transfer, item.id == id, item.isActive else { return }
        switch event.type {
        case "waiting" where item.phase == .waiting:
            if Self.validPin(event.pin) { item.pin = event.pin }
        case "progress" where item.phase != .offer:
            item.phase = .progress
        case "finished" where item.phase != .offer:
            item.phase = .finished
            if item.incoming, item.kind == "files", let saved = event.files, saved.count == item.files.count {
                item.savedFileURLs = saved.compactMap(savedFileURL)
                item.files = saved.map(Self.label)
            }
            if item.incoming && item.kind != "files" {
                guard let text = event.text else {
                    item.phase = .failed
                    item.message = "未收到完整内容，请重新发送。"
                    update(item)
                    return
                }
                receivedText = text
            }
        case "rejected": item.phase = .rejected
        case "cancelled": item.phase = .cancelled
        case "error":
            item.phase = .failed
            item.message = event.message ?? "传输失败，请检查设备和网络后重试。"
        default: return
        }
        if let total = event.total, total > 0 { item.total = total }
        if let done = event.done { item.done = min(done, item.total) }
        update(item)
    }

    private func update(_ next: QuickTransfer?) {
        let changed = next?.id != transfer?.id || next?.phase != transfer?.phase
        if next?.id != transfer?.id { receivedText = nil }
        transfer = next
        guard changed else { return }
        deadline?.cancel()
        refreshAlert?()
        guard let next, next.phase == .offer || next.phase == .waiting else { return }
        deadline = Task { [weak self, offerTimeout] in
            do { try await Task.sleep(for: offerTimeout) } catch { return }
            guard let self, transfer?.id == next.id, transfer?.phase == next.phase else { return }
            if next.phase == .offer { reject() } else { cancel() }
        }
    }
}
