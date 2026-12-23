import AppKit
import Testing
@testable import BridgeCore
@testable import DropBridgeMac

@MainActor
struct QuickShareTests {
    @MainActor private final class Transport: QuickShareTransport {
        var directory: URL?
        var commands: [QuickCommand] = []
        var stopped = false
        var receive: (@MainActor @Sendable (QuickEvent?) -> Void)?

        func start(directory: URL, receive: @escaping @MainActor @Sendable (QuickEvent?) -> Void) {
            self.directory = directory
            self.receive = receive
            receive(QuickEvent(type: "ready"))
        }
        func send(_ command: QuickCommand) { commands.append(command) }
        func stop() { stopped = true }

        func offer(_ id: String = "a", pin: String? = "0142", kind: String = "files",
                   files: [String] = ["照片.jpg"]) {
            receive?(QuickEvent(type: "offer", id: id, direction: "in", name: "Pixel\n 6", pin: pin,
                                files: kind == "files" ? files : [], total: 22, kind: kind))
        }
    }

    private let transport = Transport()
    private let peer = QuickPeer(id: "device", name: "Pixel 6")
    private func started() -> QuickShareModel {
        let model = QuickShareModel { transport }
        model.setEnabled(true)
        return model
    }

    @Test func optInAndSleepInvalidateOldSessions() {
        let replacement = Transport()
        var queue = [transport, replacement]
        let model = QuickShareModel { queue.removeFirst() }
        #expect(!model.enabled && !model.ready && transport.directory == nil)
        model.setEnabled(true)
        #expect(transport.directory?.lastPathComponent == "DropBridge")
        transport.offer()
        model.sleep()
        #expect(transport.stopped && model.transfer == nil && !model.ready)
        model.wake()
        transport.offer("stale")
        transport.receive?(nil)
        #expect(model.ready && model.transfer == nil)
        replacement.offer("new")
        #expect(model.transfer?.id == "new")
        model.setEnabled(false)
        replacement.offer("more")
        #expect(!model.enabled && replacement.stopped && model.transfer == nil)
    }

    @Test func unconfirmedOrConcurrentTransfersCannotPublishContent() {
        let model = started()
        transport.offer()
        #expect(model.transfer?.name == "Pixel 6")
        #expect(model.transfer?.pin == "0142")
        #expect(transport.commands.isEmpty)
        transport.receive?(QuickEvent(type: "finished", id: "a", text: "ignored"))
        transport.offer("b")
        #expect(transport.commands == [QuickCommand(op: "reject", id: "b")])
        #expect(model.transfer?.phase == .offer)
        model.reject()
        model.accept()
        transport.receive?(QuickEvent(type: "finished", id: "a"))
        #expect(transport.commands.last == QuickCommand(op: "reject", id: "a"))
        #expect(model.transfer?.phase == .rejected)
    }

    @Test func rejectsInvalidVerificationCodes() {
        let model = started()
        for pin: String? in [nil, "", "123", "1a23", "１２３４"] {
            transport.offer(pin: pin)
            #expect(model.transfer == nil)
        }
        #expect(transport.commands == Array(repeating: QuickCommand(op: "reject", id: "a"), count: 5))
    }

    @Test func receiveRequiresMatchingIDAndExplicitConfirmation() {
        let model = started()
        transport.offer()
        model.accept()
        model.accept()
        #expect(transport.commands == [QuickCommand(op: "accept", id: "a")])
        transport.receive?(QuickEvent(type: "progress", id: "a", done: 15))
        transport.receive?(QuickEvent(type: "finished", id: "other"))
        #expect(model.transfer?.phase == .progress && model.transfer?.done == 15)
        transport.receive?(QuickEvent(type: "finished", id: "a", files: ["1_照片.jpg"], done: 22))
        #expect(model.transfer?.files == ["1_照片.jpg"])
        #expect(model.transfer?.phase == .finished && model.transfer?.done == 22)
        model.dismiss()
        #expect(model.transfer == nil)
    }

    @Test(arguments: [["照片.jpg"], ["照片.jpg", " 项目 #1.txt"]])
    func revealSelectsOnlyTheActualSavedFiles(_ offered: [String]) throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        var saved = offered
        saved[0] = "1_照片.jpg"
        let urls = saved.map { inbox.appendingPathComponent($0) }
        for file in urls + [inbox.appendingPathComponent("照片.jpg")] { try Data().write(to: file) }
        let model = QuickShareModel(directory: inbox) { transport }
        model.setEnabled(true)
        transport.offer(files: offered)
        model.accept()
        transport.receive?(QuickEvent(type: "finished", id: "a", files: saved, done: 22))
        var selected: [URL] = []
        model.reveal(select: { selected = $0 }, openFolder: { _ in false })
        #expect(selected == urls)
        #expect(model.transfer == nil)
    }

    @Test func revealSkipsMissingFilesAndPathsOutsideTheInbox() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let inbox = root.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = inbox.appendingPathComponent("留存.txt")
        let other = root.appendingPathComponent("other.txt")
        try Data().write(to: file)
        try Data().write(to: other)
        try FileManager.default.createSymbolicLink(at: inbox.appendingPathComponent("link"), withDestinationURL: other)
        let names = ["已移走.txt", "留存.txt", "../other.txt", "link", other.path]
        let model = QuickShareModel(directory: inbox) { transport }
        model.setEnabled(true)
        transport.offer(files: names)
        model.accept()
        transport.receive?(QuickEvent(type: "finished", id: "a", files: names, done: 22))
        var selected: [URL] = []
        model.reveal(select: { selected = $0 }, openFolder: { _ in false })
        #expect(selected == [file])
    }

    @Test func revealFallsBackToInboxWithoutGuessingTheOriginalName() throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        try Data().write(to: inbox.appendingPathComponent("照片.jpg"))
        let model = QuickShareModel(directory: inbox) { transport }
        model.setEnabled(true)
        transport.offer()
        model.accept()
        transport.receive?(QuickEvent(type: "finished", id: "a", done: 22))
        var opened: URL?
        model.reveal(select: { _ in Issue.record("未知保存名时不应选中同名旧文件") },
                     openFolder: { opened = $0; return false })
        #expect(opened == inbox)
        #expect(model.errorMessage != nil && model.transfer != nil)
        model.reveal(select: { _ in Issue.record("不应选中文件") }, openFolder: { $0 == inbox })
        #expect(model.errorMessage == nil && model.transfer == nil)
    }

    @Test func sharedTextNeedsManualCopyAndCannotEchoToADB() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let before = board.changeCount
        let model = started()
        transport.offer(kind: "text")
        model.accept()
        transport.receive?(QuickEvent(type: "finished", id: "a", text: "测试\n内容"))
        #expect(board.changeCount == before)
        model.copyReceivedText(to: board)
        #expect(board.string(forType: .string) == "测试\n内容")
        #expect(model.transfer == nil)
        let sample = PasteboardSource(pasteboard: board).snapshot(ifChangedSince: before)
        guard case .skipped(_, .sensitive) = sample else {
            Issue.record("Quick Share copy must be skipped by automatic sync")
            return
        }
    }

    @Test func revalidateDiscoveryAfterPickerAndCancelOnlyThisUpload() throws {
        let model = started()
        let files = [URL(filePath: "/tmp/假 文件.jpg")]
        transport.receive?(QuickEvent(type: "peers", peers: [peer]))
        var picked: QuickPeer?
        model.requestFiles = { picked = $0 }
        model.chooseFiles(for: peer)
        #expect(picked == peer)
        transport.receive?(QuickEvent(type: "peers", peers: []))
        model.send(files, to: peer)
        #expect(model.errorMessage != nil && transport.commands.isEmpty)
        transport.receive?(QuickEvent(type: "peers", peers: [peer]))
        model.send(files, to: peer)
        let id = try #require(model.transfer?.id)
        #expect(transport.commands == [QuickCommand(op: "send", id: id, peer: peer.id, files: files.map(\.path))])
        transport.receive?(QuickEvent(type: "waiting", id: id, pin: "0001", total: 17))
        #expect(model.transfer?.pin == "0001" && model.transfer?.total == 17)
        model.cancel()
        transport.receive?(QuickEvent(type: "finished", id: id))
        #expect(transport.commands.last == QuickCommand(op: "cancel", id: id))
        #expect(model.transfer?.phase == .cancelled)
    }

    @Test func timeoutRejectsWithoutUserConsent() async throws {
        let model = QuickShareModel(offerTimeout: .milliseconds(5)) { transport }
        model.setEnabled(true)
        transport.offer()
        let end = ContinuousClock.now + .seconds(2)
        while model.transfer?.phase == .offer && ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(transport.commands == [QuickCommand(op: "reject", id: "a")])
        #expect(model.transfer?.phase == .rejected)
    }

    @Test func helperFailureDisablesVisibility() {
        let model = started()
        transport.receive?(QuickEvent(type: "peers", peers: [peer]))
        transport.receive?(nil)
        #expect(!model.ready && !model.enabled && model.peers.isEmpty && model.errorMessage != nil)
    }

    @Test func networkChangeTriggersReannounceOnlyWhenReady() {
        let model = QuickShareModel { transport }
        model.networkChanged()
        #expect(transport.commands.isEmpty)
        model.setEnabled(true)
        model.networkChanged()
        #expect(transport.commands == [QuickCommand(op: "announce")])
        model.sleep()
        model.networkChanged()
        #expect(transport.commands == [QuickCommand(op: "announce")])
    }

    @Test func processReadsSplitEventsAndExchangesCommands() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("fixture")
        let script = #"""
        #!/bin/sh
        set -eu
        cd "$1"
        printf '%s' '{"type":"rea'
        sleep 0.04
        printf '%s\n' 'dy"}' '{"type":"offer","direction":"in","id":"receipt","pin":"0071","kind":"files","files":["文档 1.pdf"],"total":31}'
        IFS= read -r line
        printf '%s' "$line" > decision
        printf '%s\n' '{"type":"finished","id":"receipt","done":31}'
        IFS= read -r line
        printf '%s' "$line" > exit-command
        """#
        try script.write(to: helper, atomically: false, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let model = QuickShareModel(directory: directory) { QuickShareProcess(executable: helper) }
        model.setEnabled(true)
        defer { model.setEnabled(false) }
        let limit = ContinuousClock.now + .seconds(5)
        while model.transfer == nil && model.enabled && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.transfer?.files == ["文档 1.pdf"])
        model.accept()
        while model.transfer?.phase == .progress && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.transfer?.phase == .finished)
        let data = try Data(contentsOf: directory.appendingPathComponent("decision"))
        #expect(try JSONDecoder().decode([String: String].self, from: data) == ["op": "accept", "id": "receipt"])
        model.setEnabled(false)
        let quit = directory.appendingPathComponent("exit-command")
        while !FileManager.default.fileExists(atPath: quit.path) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: quit)) == ["op": "quit"])
    }
}
