import Darwin
import Foundation
import Testing
@testable import BridgeCore

private let phone = Endpoint(host: "192.0.2.20", port: 32567)

/// A fake executable, resource bundle and application support folder per test.
/// Only event names are written to the trace. Nothing reaches a real ADB server.
private final class WirelessFixture: Sendable {
    let directory: URL
    let executable: URL
    let environment: WirelessEnvironment

    init(_ mode: String = "ok", heartbeat: Duration = .seconds(3),
         acknowledgement: Duration = .seconds(3)) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        executable = directory.appendingPathComponent("fake adb")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let jar = directory.appendingPathComponent("ClipboardAgent.jar")
        let bytes = Data("synthetic jar".utf8)
        try bytes.write(to: jar)
        try (AgentResource.hash(bytes) + "\n").write(to: jar.appendingPathExtension("sha256"),
                                                  atomically: true, encoding: .utf8)
        try mode.write(to: directory.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        try Self.script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        environment = WirelessEnvironment(executable: { [executable] in executable }, resources: directory,
            directory: directory.appendingPathComponent("registrations"), local: { $0.host == phone.host },
            browse: { AsyncThrowingStream { $0.finish() } }, heartbeat: heartbeat, acknowledgement: acknowledgement)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    var trace: [String] {
        let url = directory.appendingPathComponent("trace")
        return (try? String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n").filter { !$0.isEmpty }) ?? []
    }

    static let script = #"""
    #!/bin/sh
    set -eu
    cd "${0%/*}"
    event() { echo "$1" >> trace; }
    bad() { event unexpected; exit 10; }
    block() {
      trap '' TERM
      mkfifo stalled
      event blocked
      read -r unused < stalled
    }
    [ "$1" = -P ] && [ "$2" -gt 1024 ] && [ "$2" != 5037 ] || bad
    [ "$ADB_MDNS_AUTO_CONNECT" = 0 ] && [ "$ADB_LOCAL_TRANSPORT_MAX_PORT" -lt 5555 ] || bad
    port=$2
    shift 2
    mode=$(cat mode)
    if [ "$*" = "--one-device no-usb-dropbridge-test start-server" ]; then
      echo "$port" > server
      event start
      exit 0
    fi
    [ "$port" = "$(cat server)" ] || bad
    case "$*" in
      kill-server) event stop; exit 0 ;;
      "pair 192.0.2.20:32568")
        [ "$#" = 2 ] && read -r code && [ "$code" = "029381" ] || bad
        event pair
        if [ "$mode" = failpair ]; then echo "Failed: Wrong password"; exit 0; fi
        echo "Enter pairing code: Successfully paired to $2 [guid=synthetic]"
        exit 0 ;;
      "connect 192.0.2.20:32567")
        event connect
        case "$mode" in
          denied) echo "Operation not permitted"; exit 1 ;;
          unauthorized) echo "failed to authenticate to $2"; exit 0 ;;
          stall) block ;;
        esac
        echo "connected to $2"
        exit 0 ;;
      "devices -l")
        echo 'List of devices attached'
        echo 'emulator-5554 device transport_id:1'
        echo 'other unauthorized transport_id:3'
        echo 'TEST123 device usb:2-3 transport_id:2'
        echo '192.0.2.20:32567 device product:oriole model:Pixel_6 transport_id:19'
        exit 0 ;;
    esac
    [ "$1" = -t ] && [ "$2" = 19 ] || bad
    shift 2
    if [ "$1" = push ]; then
      [ "$#" = 3 ] && [ "$2" = "$PWD/ClipboardAgent.jar" ] && [ "$3" = "$(cat remote)/ClipboardAgent.jar" ] || bad
      event push
      exit 0
    fi
    [ "$1" = shell ] && [ "$2" = -T ] || bad
    shift 2
    case "$*" in
      "dumpsys adb")
        if [ "$mode" = wrongtls ]; then echo "tls_port: 32566"; else echo "  tls_port: 32567"; fi ;;
      "getprop ro.serialno") event serial; echo TEST123 ;;
      "getprop ro.kernel.qemu") if [ "$mode" = emulator ]; then echo 1; else echo 0; fi ;;
      "getprop ro.boot.qemu") echo ;;
      "getprop ro.product.model") echo 'Pixel 6' ;;
      "getprop ro.product.device") echo oriole ;;
      "getprop ro.product.manufacturer") echo Google ;;
      "getprop ro.build.version.sdk") if [ "$mode" = old ]; then echo 36; else echo 37; fi ;;
      "mkdir -m 700 /data/local/tmp/dropbridge-"*) echo "$4" > remote; event mkdir ;;
      "chmod 0444 "*) event readonly ;;
      "stat -c %a "*) if [ "$mode" = writable ]; then echo 644; else echo 444; fi ;;
      "sha256sum "*)
        event sha
        if [ "$mode" = corrupt ]; then echo "bad  $2"; else echo "$(cat ClipboardAgent.jar.sha256)  $2"; fi ;;
      "rm -f /data/local/tmp/dropbridge-"*"/ClipboardAgent.jar")
        [ "$3" = "$(cat remote)/ClipboardAgent.jar" ] || bad
        if [ "$mode" = cleanupfailed ]; then event lost; exit 1; fi
        event remove ;;
      "rmdir /data/local/tmp/dropbridge-"*) [ "$2" = "$(cat remote)" ] || bad; event rmdir ;;
      CLASSPATH=*)
        [ "$#" = 4 ] && [ "$*" = "CLASSPATH=$(cat remote)/ClipboardAgent.jar app_process /system/bin ClipboardAgent" ] || bad
        event agent
        if [ "$mode" = incompatible ]; then echo 'ERROR INCOMPATIBLE'; exit 1; fi
        if [ "$mode" = outoforder ]; then echo 'STATE UNLOCKED'; exit 0; fi
        echo "READY 1"
        if [ "$mode" = locked ]; then echo 'STATE LOCKED'; else echo 'STATE UNLOCKED'; fi
        if [ "$mode" = eof ]; then exit 0; fi
        if [ "$mode" = noread ]; then block; fi
        while read -r verb session sequence payload; do
          [ "$verb" = SET ] && [ -n "$payload" ] || bad
          event set
          case "$mode" in
            badseq) echo "ACK $session 999 OK" ;;
            wrongsession) echo "ACK 00000000-0000-0000-0000-000000000000 $sequence OK" ;;
            reject) echo "ACK $session $sequence ERROR" ;;
            lock) echo "STATE LOCKED" ;;
            timeout) echo "STATE UNLOCKED" ;;
            *) echo "ACK $session $sequence OK" ;;
          esac
        done
        event eof ;;
      *) bad ;;
    esac
    """#
}

struct WirelessTests {
    @Test func addressAndDiscoveryHintsAreStrict() throws {
        let local = inet_addr("192.0.2.1"), mask = inet_addr("255.255.255.0")
        #expect(phone.isPeer(of: local, mask: mask))
        for host in ["192.0.2.1", "192.0.2.255", "192.0.2.0", "192.0.3.2", "127.0.0.1", "192.0.2.3;id"] {
            #expect(!Endpoint(host: host, port: 12345).isPeer(of: local, mask: mask))
        }
        #expect(!Endpoint(host: phone.host, port: 5555).isPeer(of: local, mask: mask))
        #expect(Advertisement.candidate(phone, name: "adb-TEST123-r4N4", txt: [:])?.hint == "TEST123")
        #expect(Advertisement.candidate(phone, name: "adb", txt: ["serialno": Data("OTHER".utf8)])?.hint == "OTHER")
        #expect(Advertisement.candidate(phone, name: "adb-TEST123-z", txt: ["serial": Data("OTHER".utf8)]) == nil)
        #expect(Advertisement.candidate(phone, name: "adb-emulator-5554-r4N4", txt: [:]) == nil)
    }

    @Test func transportSelectionIsUnambiguous() throws {
        let good = "192.0.2.20:32567 device transport_id:19"
        #expect(try AdbServer.transport(for: phone, in: "TEST device usb:1 transport_id:3\n" + good) == "19")
        for bad in [good + "\n" + good, good + " transport_id:20", good + "x", good + " usb:1",
                    "192.0.2.20:32567 offline transport_id:19", "192.0.2.20:32568 device transport_id:19"] {
            #expect(throws: Problem.self) { try AdbServer.transport(for: phone, in: bad) }
        }
        for bad in ["not_tls_port: 32567", "tls_port: 325678", "tls_port=32567\ntls_port=32567", ""] {
            #expect(throws: Problem.identity) { try AdbServer.verifyTLS(bad, port: phone.port) }
        }
    }

    @Test func rejectsInvalidInputsBeforeLaunching() async throws {
        let fixture = try WirelessFixture()
        let link = WirelessLink(environment: fixture.environment)
        for invalid in [Endpoint(host: phone.host, port: 5555), Endpoint(host: "192.0.3.1", port: 12345),
                        Endpoint(host: "192.0.2.20\n", port: 12345)] {
            await #expect(throws: Problem.invalidAddress) { try await link.connect(invalid, expectedID: nil) }
        }
        for code in ["", "12345", "１２３４５６", "123456\n"] {
            await #expect(throws: Problem.pairing) { try await link.pair(PairRequest(endpoint: phone, code: code)) }
        }
        #expect(fixture.trace.isEmpty)
    }

    @Test func discoveryErrorsAndReset() async throws {
        let fixture = try WirelessFixture()
        var env = fixture.environment
        env.browse = { AsyncThrowingStream { $0.finish(throwing: Problem.permission) } }
        let link = WirelessLink(environment: env)
        for await _ in await link.discover() { Issue.record("unexpected device") }
        #expect(await link.discoveryProblem() == .permission)
        let jar = fixture.directory.appendingPathComponent("ClipboardAgent.jar")
        try Data("modified".utf8).write(to: jar)
        for await _ in await link.discover() { Issue.record("unexpected device") }
        #expect(await link.discoveryProblem() == .incompatible)
        try FileManager.default.removeItem(at: jar)
        for await _ in await link.discover() { Issue.record("unexpected device") }
        #expect(await link.discoveryProblem() == .missingAgent)
        env.executable = { throw Problem.missingADB }
        let missing = WirelessLink(environment: env)
        for await _ in await missing.discover() { Issue.record("unexpected device") }
        #expect(await missing.discoveryProblem() == .missingADB)
        #expect(fixture.trace.isEmpty)
    }

    @Test func pairingUsesStdinAndSeparatePort() async throws {
        for mode in ["ok", "failpair"] {
            let fixture = try WirelessFixture(mode)
            let link = WirelessLink(environment: fixture.environment)
            let request = PairRequest(endpoint: Endpoint(host: phone.host, port: 32568), code: "029381")
            if mode == "ok" { try await link.pair(request) }
            else { await #expect(throws: Problem.pairing) { try await link.pair(request) } }
            #expect(fixture.trace == ["start", "pair", "stop"])
        }
    }

    @Test func advertisedAndBoundSerialMustBothMatch() async throws {
        let fixture = try WirelessFixture()
        var env = fixture.environment
        env.browse = { AsyncThrowingStream { output in
            output.yield([Candidate(endpoint: phone, label: "Pixel 6", hint: "OTHER")])
            output.finish()
        } }
        let link = WirelessLink(environment: env)
        for await list in await link.discover() { #expect(list.first?.hint == "OTHER") }
        await #expect(throws: Problem.pairing) { try await link.pair(PairRequest(endpoint: phone, code: "029381")) }
        await #expect(throws: Problem.identity) { try await link.connect(phone, expectedID: nil) }
        let manual = WirelessLink(environment: fixture.environment)
        await #expect(throws: Problem.identity) { try await manual.connect(phone, expectedID: "OTHER") }
        #expect(fixture.trace == ["start", "connect", "serial", "stop", "start", "connect", "serial", "stop"])
    }

    @Test func rejectsUnverifiedTargetsBeforeUpload() async throws {
        for (mode, problem) in [("wrongtls", Problem.identity), ("emulator", .identity), ("old", .incompatible),
                                ("denied", .permission), ("unauthorized", .authorization)] {
            let fixture = try WirelessFixture(mode)
            let link = WirelessLink(environment: fixture.environment)
            await #expect(throws: problem) { try await link.connect(phone, expectedID: "TEST123") }
            #expect(!fixture.trace.contains("push"))
            #expect(fixture.trace.last == "stop")
        }
    }

    @Test func rejectsCorruptOrUnreadyAgentAndCleansIt() async throws {
        for mode in ["writable", "corrupt", "incompatible", "outoforder"] {
            let fixture = try WirelessFixture(mode)
            let link = WirelessLink(environment: fixture.environment)
            await #expect(throws: Problem.incompatible) { try await link.connect(phone, expectedID: nil) }
            #expect(fixture.trace.contains("push"))
            if mode == "writable" || mode == "corrupt" { #expect(!fixture.trace.contains("agent")) }
            #expect(fixture.trace.suffix(3) == ["remove", "rmdir", "stop"])
        }
    }

    @Test func boundsWritesAndJoinsEvenWhenCancelled() async throws {
        let fixture = try WirelessFixture()
        let link = WirelessLink(environment: fixture.environment)
        let session = try await link.connect(phone, expectedID: "TEST123")
        #expect(!session.locked && session.label == "Pixel 6")
        let frame = TextFrame(session: session.id, seq: 3, text: String(repeating: "x", count: 65536))
        let ack = try await link.write(frame, in: session)
        #expect(ack.session == session.id && ack.seq == 3)
        await #expect(throws: Problem.write) { try await link.write(frame, in: session) }
        let next = TextFrame(session: session.id, seq: 7, text: "test")
        #expect(try await link.write(next, in: session).seq == 7)
        let closing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await link.close(session)
        }
        await closing.value
        #expect(fixture.trace == ["start", "connect", "serial", "mkdir", "push", "readonly", "sha",
                                  "agent", "set", "set", "eof", "remove", "rmdir", "stop"])
        await #expect(throws: Problem.write) { try await link.write(next, in: session) }
        await link.shutdown()
    }

    @Test func failuresCannotAcknowledgeOrReplay() async throws {
        for mode in ["badseq", "wrongsession", "reject", "lock", "timeout"] {
            let fixture = try WirelessFixture(mode, acknowledgement: .milliseconds(300))
            let link = WirelessLink(environment: fixture.environment)
            let session = try await link.connect(phone, expectedID: nil)
            let frame = TextFrame(session: session.id, seq: 1, text: "new")
            await #expect(throws: mode == "timeout" ? Problem.timeout : .write) {
                try await link.write(frame, in: session)
            }
            await link.shutdown()
            #expect(fixture.trace.filter { $0 == "set" }.count == 1)
            #expect(fixture.trace.suffix(3) == ["remove", "rmdir", "stop"])
        }
    }

    @Test func heartbeatLossEOFAndInitialLock() async throws {
        for mode in ["locked", "eof"] {
            let fixture = try WirelessFixture(mode, heartbeat: .milliseconds(600))
            let link = WirelessLink(environment: fixture.environment)
            let session = try await link.connect(phone, expectedID: nil)
            if mode == "locked" {
                #expect(session.locked)
                let frame = TextFrame(session: session.id, seq: 1, text: "discard")
                await #expect(throws: Problem.write) { try await link.write(frame, in: session) }
            }
            var iterator = session.events.makeAsyncIterator()
            guard case .disconnected(let problem) = await iterator.next() else {
                Issue.record("missing disconnect"); return
            }
            #expect(problem == (mode == "locked" ? .timeout : .network))
            await link.shutdown()
            #expect(!fixture.trace.contains("set"))
            #expect(fixture.trace.last == "stop")
        }
    }

    @Test func cancelledConnectInterruptsStalledChildAndReapsServer() async throws {
        let fixture = try WirelessFixture("stall")
        let link = WirelessLink(environment: fixture.environment)
        let task = Task { try await link.connect(phone, expectedID: nil) }
        let deadline = ContinuousClock.now + .seconds(4)
        while !fixture.trace.contains("blocked"), ContinuousClock.now < deadline { await Task.yield() }
        #expect(fixture.trace.last == "blocked")
        let cancel = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(cancel.duration(to: .now) < .seconds(3))
        #expect(fixture.trace == ["start", "connect", "blocked", "stop"])
    }

    @Test func timeoutAlsoBoundsAnUnconsumedPipe() async throws {
        let fixture = try WirelessFixture("noread", acknowledgement: .milliseconds(300))
        let link = WirelessLink(environment: fixture.environment)
        let session = try await link.connect(phone, expectedID: nil)
        let frame = TextFrame(session: session.id, seq: 1, text: String(repeating: "x", count: 65_536))
        let sent = ContinuousClock.now
        await #expect(throws: Problem.timeout) { try await link.write(frame, in: session) }
        #expect(sent.duration(to: .now) < .seconds(2))
        await link.shutdown()
        #expect(fixture.trace.suffix(4) == ["blocked", "remove", "rmdir", "stop"])
    }

    @Test func cleanupRetriesOnlyAfterRevalidatingTheSamePhone() async throws {
        let fixture = try WirelessFixture("cleanupfailed")
        let link = WirelessLink(environment: fixture.environment)
        let old = try await link.connect(phone, expectedID: nil)
        await link.close(old)
        #expect(fixture.trace.suffix(2) == ["lost", "stop"])
        try "ok".write(to: fixture.directory.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
        await #expect(throws: Problem.identity) { try await link.connect(phone, expectedID: "OTHER") }
        #expect(!fixture.trace.contains("remove"))
        let fresh = try await link.connect(phone, expectedID: "TEST123")
        #expect(fresh.id != old.id)
        await link.close(old)
        let frame = TextFrame(session: old.id, seq: 1, text: "discard")
        await #expect(throws: Problem.write) { try await link.write(frame, in: old) }
        #expect(fixture.trace.suffix(8) == ["serial", "remove", "rmdir", "mkdir", "push", "readonly", "sha", "agent"])
        await link.close(fresh)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.environment.directory.path).isEmpty)
    }
}
