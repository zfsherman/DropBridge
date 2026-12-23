import Darwin
import Foundation
import dnssd

extension Endpoint {
    var address: String { "\(host):\(port)" }

    func isLocal() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return false }
        defer { freeifaddrs(head) }
        var matched = false
        var item: UnsafeMutablePointer<ifaddrs>? = head
        while let current = item {
            let interface = current.pointee
            item = interface.ifa_next
            guard let addr = interface.ifa_addr, addr.pointee.sa_family == AF_INET,
                  let mask = interface.ifa_netmask else { continue }
            let local = UnsafeRawPointer(addr).loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr
            guard local != inet_addr(host) else { return false }
            let required = UInt32(IFF_UP | IFF_RUNNING | IFF_BROADCAST)
            guard interface.ifa_flags & required == required,
                  interface.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            let netmask = UnsafeRawPointer(mask).loadUnaligned(as: sockaddr_in.self).sin_addr.s_addr
            if isPeer(of: local, mask: netmask) { matched = true }
        }
        return matched
    }

    func isPeer(of local: in_addr_t, mask: in_addr_t) -> Bool {
        guard Endpoint(address) == self, port != 5555, mask != 0 else { return false }
        let remote = inet_addr(host)
        return remote != local && remote & mask == local & mask
            && remote & ~mask != 0 && remote & ~mask != ~mask
    }
}

enum Advertisement {
    static func validSerial(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 95
        } && !value.lowercased().hasPrefix("emulator-") && value.lowercased() != "unknown"
    }

    private static func serial(in name: String) -> String? {
        guard name.hasPrefix("adb-"), let split = name.lastIndex(of: "-"),
              split > name.index(name.startIndex, offsetBy: 3), split != name.index(before: name.endIndex)
        else { return nil }
        return String(name[..<split].dropFirst(4))
    }

    static func candidate(_ endpoint: Endpoint, name: String, txt: [String: Data]) -> Candidate? {
        var hints = Set([serial(in: name)].compactMap { $0 })
        guard !name.lowercased().hasPrefix("emulator-") else { return nil }
        for (key, data) in txt {
            let value = String(decoding: data, as: UTF8.self)
            switch key.lowercased() {
            case "serial", "serialno", "ro.serialno", "adb_serial": hints.insert(value)
            case "guid":
                if let id = serial(in: value) { hints.insert(id) }
            default: break
            }
        }
        guard hints.count <= 1, hints.allSatisfy(validSerial) else { return nil }
        return Candidate(endpoint: endpoint, label: "Android", hint: hints.first)
    }
}

/// Each DNS-SD callback and every ref teardown runs on the same queue. Keep interface
/// indexes through resolution so a similarly named service cannot replace a peer.
@MainActor final class BonjourBrowser {
    typealias Feed = AsyncThrowingStream<[Candidate], Error>
    private struct Key: Hashable {
        let name: String
        let index: UInt32
    }
    private struct Record {
        let key: Key
        var port: UInt16 = 0
        var txt: [String: Data] = [:]
        var addresses: Set<Endpoint> = []
    }
    private var browser: DNSServiceRef?
    private var services: [DNSServiceRef: Record] = [:]
    private let output: Feed.Continuation
    private init(_ output: Feed.Continuation) { self.output = output }
    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    static func scan() -> Feed {
        let (feed, output) = Feed.makeStream(bufferingPolicy: .bufferingNewest(1))
        let scanner = BonjourBrowser(output)
        output.onTermination = { _ in Task { @MainActor in scanner.stop() } }
        scanner.start()
        return feed
    }

    private func start() {
        let error = DNSServiceBrowse(&browser, 0, 0, "_adb-tls-connect._tcp", "local.", { _, flags, index, error, name, _, _, ctx in
            guard let ctx else { return }
            let scanner = Unmanaged<BonjourBrowser>.fromOpaque(ctx).takeUnretainedValue()
            guard scanner.accept(error), let name else { return }
            let key = Key(name: String(cString: name), index: index)
            if flags & UInt32(kDNSServiceFlagsAdd) != 0 {
                scanner.resolve(key)
            } else {
                for (ref, service) in scanner.services where service.key == key {
                    scanner.services[ref] = nil
                    DNSServiceRefDeallocate(ref)
                }
                scanner.publish()
            }
        }, context)
        guard accept(error), let browser else { return }
        _ = accept(DNSServiceSetDispatchQueue(browser, .main))
    }

    private func resolve(_ key: Key) {
        guard !services.values.contains(where: { $0.key == key }), services.count < 64 else { return }
        var ref: DNSServiceRef?
        let error = DNSServiceResolve(&ref, 0, key.index, key.name, "_adb-tls-connect._tcp", "local.", {
            ref, _, _, error, _, host, port, size, txt, ctx in
            guard let ctx else { return }
            let scanner = Unmanaged<BonjourBrowser>.fromOpaque(ctx).takeUnretainedValue()
            guard let ref, var record = scanner.services.removeValue(forKey: ref) else { return }
            defer { DNSServiceRefDeallocate(ref) }
            guard scanner.accept(error, lookup: true), let host else { return }
            record.port = UInt16(bigEndian: port)
            if let txt, size > 0 {
                record.txt = NetService.dictionary(fromTXTRecord: Data(bytes: txt, count: Int(size)))
            }
            scanner.lookup(record, host: String(cString: host))
        }, context)
        guard accept(error, lookup: true), let ref else { return }
        track(ref, record: Record(key: key))
    }

    private func lookup(_ record: Record, host: String) {
        var ref: DNSServiceRef?
        let error = DNSServiceGetAddrInfo(&ref, 0, record.key.index, UInt32(kDNSServiceProtocol_IPv4), host, {
            ref, flags, _, error, _, addr, _, ctx in
            guard let ctx else { return }
            let scanner = Unmanaged<BonjourBrowser>.fromOpaque(ctx).takeUnretainedValue()
            guard let ref, let record = scanner.services[ref] else { return }
            guard scanner.accept(error, lookup: true) else {
                scanner.services[ref] = nil
                DNSServiceRefDeallocate(ref)
                scanner.publish()
                return
            }
            guard let addr, addr.pointee.sa_family == AF_INET else { return }
            let ip = UnsafeRawPointer(addr).loadUnaligned(as: sockaddr_in.self).sin_addr
            let host = withUnsafeBytes(of: ip.s_addr) { $0.map(String.init).joined(separator: ".") }
            let endpoint = Endpoint(host: host, port: record.port)
            if flags & UInt32(kDNSServiceFlagsAdd) != 0, endpoint.isLocal() {
                scanner.services[ref]?.addresses.insert(endpoint)
            } else {
                scanner.services[ref]?.addresses.remove(endpoint)
            }
            scanner.publish()
        }, context)
        guard accept(error, lookup: true), let ref else { return }
        track(ref, record: record)
    }

    // Failed lookups must free their slot so a new announcement can be resolved.
    private func track(_ ref: DNSServiceRef, record: Record) {
        guard accept(DNSServiceSetDispatchQueue(ref, .main), lookup: true) else {
            DNSServiceRefDeallocate(ref)
            return
        }
        services[ref] = record
    }

    private func accept(_ error: DNSServiceErrorType, lookup: Bool = false) -> Bool {
        guard error != kDNSServiceErr_NoError else { return true }
        if error == kDNSServiceErr_PolicyDenied || error == kDNSServiceErr_NoAuth || error == kDNSServiceErr_NotPermitted {
            output.finish(throwing: Problem.permission)
        } else if !lookup {
            output.finish(throwing: Problem.network)
        }
        return false
    }

    private func publish() {
        var items: [Endpoint: Candidate] = [:]
        var conflicts: Set<Endpoint> = []
        for service in services.values {
            for endpoint in service.addresses {
                guard let candidate = Advertisement.candidate(endpoint, name: service.key.name, txt: service.txt)
                else { continue }
                if let existing = items[endpoint], existing.hint != candidate.hint { conflicts.insert(endpoint) }
                items[endpoint] = candidate
            }
        }
        output.yield(items.values.filter { !conflicts.contains($0.endpoint) }
            .sorted { $0.endpoint.address < $1.endpoint.address })
    }

    private func stop() {
        if let browser { DNSServiceRefDeallocate(browser) }
        browser = nil
        for ref in services.keys { DNSServiceRefDeallocate(ref) }
        services.removeAll()
    }
}
