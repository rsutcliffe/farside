import FastLink
import Foundation

/// How a Mac is reached just now. A Mac found by Bonjour is local without asking.
enum MacRoute: Equatable {
    case local, mesh, unreachable

    /// An address on a mesh network: NordVPN Meshnet or Tailscale, by name or by their 100.64 to 100.127 numbers.
    static func isMesh(_ host: String) -> Bool {
        let host = host.lowercased()
        if host.hasSuffix(".nord") || host.hasSuffix(".ts.net") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        return parts.count == 4 && host.split(separator: ".").count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// Every address known for it, the typed ones first, each once.
    static func all(of computer: Computer) -> [String] {
        var seen: Set<String> = []
        return ([computer.host, computer.remoteHost ?? ""] + (computer.otherHosts ?? [])).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func meshAddresses(of computer: Computer) -> [String] { all(of: computer).filter { isRemote($0, of: computer) } }

    private static func isRemote(_ host: String, of computer: Computer) -> Bool {
        isMesh(host) || host.lowercased() == computer.remoteHost?.lowercased()
    }

    /// What the two address boxes show: what was typed, or what has been learnt.
    static func shown(of computer: Computer) -> (local: String, remote: String) {
        let all = all(of: computer)
        return (all.first { !isRemote($0, of: computer) } ?? "", computer.remoteHost ?? all.first(where: isMesh) ?? "")
    }

    /// Every way to it, local ones first: Meshnet is for when those do not answer, whichever one was saved.
    static func addresses(of computer: Computer) -> [String] {
        all(of: computer).filter { !isRemote($0, of: computer) } + meshAddresses(of: computer)
    }

    static func meshName(of computer: Computer) -> String {
        meshAddresses(of: computer).contains { $0.lowercased().hasSuffix(".ts.net") } ? "Tailscale" : "Meshnet"
    }

    /// Its local addresses are asked first. Nil behind a jump host, where this device cannot ask.
    static func find(_ computer: Computer, answers: @Sendable ([String], Int) async -> String? = { await Reach.first($0, port: $1) }) async -> MacRoute? {
        guard (computer.jumpHost ?? "").isEmpty else { return nil }
        let local = addresses(of: computer).filter { !isRemote($0, of: computer) }
        let ports = [computer.isPaired ? Int(FastLinkInfo.port) : computer.screenSharingPort, computer.sshPort]
        for (hosts, route) in [(local, MacRoute.local), (meshAddresses(of: computer), .mesh)] where !hosts.isEmpty {
            for port in ports where await answers(hosts, port) != nil { return route }
        }
        return .unreachable
    }
}
