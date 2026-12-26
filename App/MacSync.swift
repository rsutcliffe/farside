import Foundation

/// Where the shared list is kept: the person's own iCloud, or a pretend one in tests.
protocol CloudStore: AnyObject {
    var dictionaryRepresentation: [String: Any] { get }
    func set(_ data: Data?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: CloudStore {}

/// What a Mac's card shares between devices. Passwords, keys and whom to trust never leave the device.
struct SharedMac: Codable, Equatable {
    var name, host, username: String
    var screenSharingPort, sshPort: Int
    var usesTunnel: Bool
    var sshSignIn: Computer.SSHSignIn
    var jumpHost, remoteHost: String?
    var otherHosts, hardwareAddresses: [String]?
    var wakesForNetwork: Bool?

    init(_ mac: Computer) {
        (name, host, username) = (mac.name, mac.host, mac.username)
        (screenSharingPort, sshPort, usesTunnel, sshSignIn) = (mac.screenSharingPort, mac.sshPort, mac.usesTunnel, mac.sshSignIn)
        (jumpHost, otherHosts, hardwareAddresses, wakesForNetwork) = (mac.jumpHost, mac.otherHosts, mac.hardwareAddresses, mac.wakesForNetwork)
        remoteHost = mac.remoteHost
    }

    /// How a password would get there.
    private var way: [String] { ["\(sshPort)", "\(screenSharingPort)", "\(usesTunnel)", jumpHost ?? ""] }

    /// The addresses a person typed, and all those known.
    private var typed: Set<String> { Set([host, remoteHost].compactMap { $0?.lowercased() }) }
    private var addresses: Set<String> { typed.union((otherHosts ?? []).map { $0.lowercased() }) }

    /// The same machine, added by hand on two devices, perhaps under different addresses. The address typed on one
    /// must be one the other knows: two Macs on different networks can share a number only their helpers reported.
    func isSameMac(_ other: SharedMac) -> Bool {
        if let mine = hardwareAddresses, let theirs = other.hardwareAddresses, !mine.isEmpty, !theirs.isEmpty, Set(mine).isDisjoint(with: theirs) { return false }
        return (!addresses.isDisjoint(with: other.typed) || !typed.isDisjoint(with: other.addresses))
            && username == other.username && sshPort == other.sshPort && screenSharingPort == other.screenSharingPort
            && usesTunnel == other.usesTunnel && (jumpHost ?? "") == (other.jumpHost ?? "")
    }

    /// Two cards for one Mac made into one. The card that knows more ways there leads, and no address is lost.
    func combined(with other: SharedMac) -> SharedMac {
        var (lead, rest) = other.addresses.count > addresses.count ? (other, self) : (self, other)
        var seen: Set<String> = [lead.host.lowercased()]
        let others = ((lead.otherHosts ?? []) + [rest.host] + (rest.otherHosts ?? [])).filter { seen.insert($0.lowercased()).inserted }
        lead.otherHosts = others.isEmpty ? nil : others
        lead.remoteHost = lead.remoteHost ?? rest.remoteHost
        lead.hardwareAddresses = lead.hardwareAddresses ?? rest.hardwareAddresses
        lead.wakesForNetwork = lead.wakesForNetwork ?? rest.wakesForNetwork
        return lead
    }

    /// A change to where the Mac is drops the trust in it, so that no password goes there unasked.
    func apply(to mac: inout Computer) {
        // An address this device already had for it is not somewhere new.
        let before = SharedMac(mac)
        if before.way != way || !typed.isSubset(of: before.addresses) { (mac.identity, mac.jumpIdentity, mac.movedElsewhere) = (nil, nil, true) }
        (mac.name, mac.host, mac.username) = (name, host, username)
        (mac.screenSharingPort, mac.sshPort, mac.usesTunnel, mac.sshSignIn) = (screenSharingPort, sshPort, usesTunnel, sshSignIn)
        (mac.jumpHost, mac.otherHosts, mac.hardwareAddresses, mac.wakesForNetwork) = (jumpHost, otherHosts, hardwareAddresses, wakesForNetwork)
        mac.remoteHost = remoteHost
    }
}

private extension Computer {
    /// Takes over what this device alone kept on another card for the same Mac.
    mutating func inherit(_ other: Computer) {
        identity = identity ?? other.identity
        jumpIdentity = jumpIdentity ?? other.jumpIdentity
        // The tunnel checks the Mac against the identity this device already trusts, so there is nothing to ask.
        if usesTunnel && identity != nil { movedElsewhere = nil }
        isPaired = isPaired || other.isPaired
        quicPin = quicPin ?? other.quicPin
        helperVersion = helperVersion ?? other.helperVersion
        helperWakes = helperWakes ?? other.helperWakes
        blursPicture = blursPicture ?? other.blursPicture
        screenSize = screenSize ?? other.screenSize
        appSizes = appSizes ?? other.appSizes
        keepsFullColour = keepsFullColour ?? other.keepsFullColour
        isMuted = isMuted ?? other.isMuted
        showsInFiles = showsInFiles ?? other.showsInFiles
        lastUsed = [lastUsed, other.lastUsed].compactMap { $0 }.max()
    }
}

enum MacSync {
    /// A removed Mac stays as an entry with nothing in it, so that a device that was away cannot bring it back.
    /// One that was merged into another says which, so that each device can carry its password across.
    private struct Entry: Codable {
        var mac: SharedMac?
        var into: UUID?
    }

    static func key(_ id: UUID) -> String { "mac-\(id.uuidString)" }
    static func data(_ mac: SharedMac?, into: UUID? = nil) -> Data? { try? JSONEncoder().encode(Entry(mac: mac, into: into)) }

    struct Merged {
        var computers: [Computer]
        var upload: [UUID: Data] = [:]
        var removed: [Computer] = []
        /// Cards that another one now stands for.
        var folded: [(from: Computer, to: UUID)] = []
    }

    static func merge(_ local: [Computer], _ cloud: [String: Any]) -> Merged {
        var entries: [UUID: Entry] = [:]
        for (key, value) in cloud where key.hasPrefix("mac-") {
            // An entry this version cannot read is left alone: it is not a removal.
            guard let id = UUID(uuidString: String(key.dropFirst(4))), let data = value as? Data, let entry = try? JSONDecoder().decode(Entry.self, from: data),
                  entry.mac.map({ (1...65535).contains($0.sshPort) && (1...65535).contains($0.screenSharingPort) }) ?? true else { continue }
            entries[id] = entry
        }
        var merged = Merged(computers: local)
        let arriving = entries.compactMap { id, entry in entry.mac.map { (id: id, mac: $0) } }
            .filter { new in !local.contains { $0.id == new.id } }
            .sorted { ($0.mac.name, $0.id.uuidString) < ($1.mac.name, $1.id.uuidString) }
        for new in arriving {
            var mac = Computer(id: new.id)
            new.mac.apply(to: &mac)
            mac.movedElsewhere = nil        // nothing is saved for it here yet
            merged.computers.append(mac)
        }
        var gone: [Computer] = []
        merged.computers = merged.computers.compactMap { mac in
            guard let entry = entries[mac.id] else { return mac }
            guard let shared = entry.mac else { gone.append(mac); return nil }
            var mac = mac
            if SharedMac(mac) != shared { shared.apply(to: &mac) }
            return mac
        }
        // Another device merged these, so what was kept here goes to the card that stayed.
        for mac in gone {
            guard let to = entries[mac.id]?.into, let i = merged.computers.firstIndex(where: { $0.id == to }) else {
                merged.removed.append(mac)
                continue
            }
            merged.computers[i].inherit(mac)
            if let was = local.first(where: { $0.id == to }) { merged.computers[i].inherit(was) }
            merged.folded.append((from: mac, to: to))
        }
        // One card for each Mac. Every device must keep the same one: the one iCloud has, then the lowest id.
        func rank(_ mac: Computer) -> (Int, String) { (entries[mac.id] == nil ? 1 : 0, mac.id.uuidString) }
        var i = 0
        while i < merged.computers.count {
            var j = i + 1
            while j < merged.computers.count {
                let (a, b) = (merged.computers[i], merged.computers[j])
                guard SharedMac(a).isSameMac(SharedMac(b)) else { j += 1; continue }
                let (kept, other) = rank(a) < rank(b) ? (a, b) : (b, a)
                var mac = kept
                SharedMac(kept).combined(with: SharedMac(other)).apply(to: &mac)
                mac.inherit(kept)
                mac.inherit(other)
                merged.computers[i] = mac
                merged.computers.remove(at: j)
                merged.folded.append((from: other, to: kept.id))
                if entries[other.id] != nil { merged.upload[other.id] = data(nil, into: kept.id) }
            }
            i += 1
        }
        for mac in merged.computers where entries[mac.id]?.mac != SharedMac(mac) { merged.upload[mac.id] = data(SharedMac(mac)) }
        return merged
    }
}
