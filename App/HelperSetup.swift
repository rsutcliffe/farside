import FastLink
import Foundation
import Tunnel
import UIKit

/// Installing Clacks Helper on a Mac from this app.
@MainActor enum HelperSetup {
    /// Nil in a build made without scripts/package-helper.sh, which then offers no install.
    static let zip = Bundle.main.url(forResource: "FarsideHelper", withExtension: "zip").flatMap { try? Data(contentsOf: $0) }
    /// Which helper the app carries, written beside it by Scripts/package-helper.sh.
    static let bundled: HelperVersion? = zip == nil ? nil : Bundle.main.url(forResource: "FarsideHelper", withExtension: "version")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap(HelperVersion.init(text:))

    /// How the Mac's helper compares with the one carried here. Only the build is compared, as it rises with every change.
    enum Standing: String {
        case unknown = "Connect to the Mac once to find out."
        case current = "Up to date"
        case older = "Update available"
        case newer = "The Mac's helper is newer than this app's"

        var button: String {
            switch self {
            case .unknown, .older: "Update Helper"
            case .current: "Reinstall Helper"
            case .newer: "Replace With This App's Helper"
            }
        }
    }

    static func standing(installed: HelperVersion?, bundled: HelperVersion?) -> Standing {
        guard let installed, let bundled else { return .unknown }
        return installed.build == bundled.build ? .current : installed.build < bundled.build ? .older : .newer
    }

    /// Where a Mac gets the helper when the app carries none, as the App Store copy does not.
    static let download = URL(string: "https://github.com/rsutcliffe/clacks/releases/latest")!
    static let whatHappens = "Clacks copies the helper to the Applications folder in your home folder on the Mac, opens it and pairs it with this device. On the Mac you then choose Allow, and allow Screen Recording and Accessibility."

    static func tunnel(to computer: Computer, password: String?) async throws -> SSHTunnel {
        let signIn: SSHTunnel.SignIn = computer.sshSignIn == .key ? .keys(try Secrets.sshKeys()) : .password(password ?? "")
        var via: JumpHost?
        if !(computer.jumpHost ?? "").isEmpty {
            guard let jump = computer.jump else { throw TunnelError.unreachable("Write the jump host as name@address, with :port if it is not 22.") }
            // Always by key, so that the Mac's password is never handed to the machine in the middle.
            via = JumpHost(host: jump.host, port: jump.port, username: jump.username, signIn: .keys(try Secrets.sshKeys()), known: computer.jumpIdentity)
        }
        return try await SSHTunnel.connect(host: computer.host, port: computer.sshPort, username: computer.username, signIn: signIn, known: computer.identity, via: via)
    }

    /// Only a Mac whose identity is already known is looked for elsewhere. A stranger at one of its old
    /// numbers is passed over, not reported as the Mac having changed.
    static func reach(_ computer: Computer, password: String?) async throws -> SSHTunnel {
        var there = computer
        // Behind a jump host the Mac's own addresses are the jump host's business, not ours.
        // A Mac not yet trusted too: the tunnel stops at the trust question before any password goes.
        if (computer.jumpHost ?? "").isEmpty, MacRoute.all(of: computer).count > 1 {
            there.host = await Reach.first(MacRoute.addresses(of: computer), port: computer.sshPort) ?? computer.host
        }
        do { return try await tunnel(to: there, password: password) }
        catch TunnelError.changedHost where there.host != computer.host { return try await tunnel(to: computer, password: password) }
    }

    /// Also pairs. A key the helper already holds is sent again, so an update asks nothing and a lost pairing comes back.
    static func install(over tunnel: SSHTunnel, for id: UUID) async throws {
        guard let zip else { return }
        let key = try Secrets.pairedKey(id) ?? PairedKey.make()
        try await HelperInstaller(tunnel).install(zip: zip, pairing: (key, UIDevice.current.name))
        try Secrets.setPairedKey(key, id)
    }
}
