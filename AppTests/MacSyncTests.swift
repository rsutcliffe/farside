import Tunnel
import Foundation
import Testing
@testable import Farside

private final class PretendCloud: CloudStore {
    var dictionaryRepresentation: [String: Any] = [:]
    func set(_ data: Data?, forKey key: String) { dictionaryRepresentation[key] = data }
    func synchronize() -> Bool { true }
}

@MainActor struct MacSyncTests {
    private let cloud = PretendCloud()

    private func device() -> ComputerStore {
        let store = ComputerStore(folder: .temporaryDirectory.appending(path: UUID().uuidString), cloud: cloud)
        store.syncs = { true }
        return store
    }

    @Test func addingEditingAndRemovingReachTheOtherDevice() throws {
        let pad = device(), phone = device()
        var mac = Computer(name: "Studio", host: "studio.local", username: "me")
        try pad.save(mac)
        phone.sync()
        #expect(phone.computers.map(\.name) == ["Studio"])
        #expect(phone.computers[0].movedElsewhere == nil)

        mac.name = "Loft"
        try pad.save(mac)
        phone.sync()
        #expect(phone.computers[0].name == "Loft")
        #expect(phone.computers[0].movedElsewhere == nil)

        try pad.remove(mac)
        phone.sync()
        #expect(phone.computers.isEmpty)
        // A connection still open on the other device does not bring it back.
        try phone.save(mac)
        #expect(phone.computers.isEmpty)
        pad.sync()
        #expect(pad.computers.isEmpty)
    }

    @Test func aDeviceThatWasAwayCannotBringARemovedMacBack() throws {
        let pad = device(), phone = device()
        let mac = Computer(name: "Studio", host: "studio.local")
        try pad.save(mac)
        phone.sync()
        phone.syncs = { false }
        try pad.remove(mac)
        phone.syncs = { true }
        phone.sync()
        #expect(phone.computers.isEmpty)
    }

    @Test func aNewAddressFromElsewhereIsNotTrustedAndWhatIsOwnStays() throws {
        let pad = device(), phone = device()
        var mac = Computer(name: "Studio", host: "studio.local")
        try pad.save(mac)
        phone.sync()
        var own = phone.computers[0]
        own.identity = try JSONDecoder().decode(HostIdentity.self, from: Data(#"{"publicKey":"ssh-ed25519 AAAA"}"#.utf8))
        own.isPaired = true
        own.blursPicture = true
        try phone.save(own)

        mac.host = "elsewhere.example"
        try pad.save(mac)
        phone.sync()
        let moved = try #require(phone.computers.first)
        #expect(moved.host == "elsewhere.example")
        #expect(moved.identity == nil)
        #expect(moved.movedElsewhere == true)
        #expect(moved.isPaired && moved.blursPicture == true)
    }

    @Test func theSameMacAddedOnBothIsListedOnce() throws {
        let pad = device(), phone = device()
        phone.syncs = { false }
        let first = Computer(name: "Studio", host: "studio.local", username: "me")
        try pad.save(first)
        try phone.save(Computer(name: "My Studio", host: "Studio.local", username: "me"))
        phone.syncs = { true }
        phone.sync()
        #expect(phone.computers.map(\.id) == [first.id])
        #expect(phone.computers[0].name == "Studio")
    }

    /// One device saved it by its Meshnet number, the other by its name, and both lists are already in iCloud.
    @Test func cardsForOneMacUnderTwoAddressesBecomeOne() throws {
        let pad = device(), phone = device()
        var far = Computer(name: "Studio M1", host: "100.64.0.1", username: "me")
        far.otherHosts = ["studio.local"]
        var near = Computer(name: "Studio", host: "Studio.local", username: "me")
        near.identity = try JSONDecoder().decode(HostIdentity.self, from: Data(#"{"publicKey":"ssh-ed25519 AAAA"}"#.utf8))
        cloud.set(MacSync.data(SharedMac(far)), forKey: MacSync.key(far.id))
        cloud.set(MacSync.data(SharedMac(near)), forKey: MacSync.key(near.id))
        pad.syncs = { false }
        try pad.save(near)
        pad.syncs = { true }

        pad.sync()
        phone.sync()
        pad.sync()
        #expect(pad.computers.count == 1)
        #expect(phone.computers.map(\.id) == pad.computers.map(\.id))
        let one = try #require(pad.computers.first)
        #expect(one.name == "Studio M1" && one.host == "100.64.0.1")
        #expect(one.otherHosts == ["studio.local"])
        #expect(one.identity == near.identity && one.movedElsewhere == nil)
    }

    @Test func macsThatOnlyShareAReportedNumberStayApart() {
        var here = Computer(name: "Here", host: "here.local", username: "me"), there = Computer(name: "There", host: "there.local", username: "me")
        here.otherHosts = ["192.168.1.2"]
        there.otherHosts = ["192.168.1.2"]
        #expect(!SharedMac(here).isSameMac(SharedMac(there)))
    }

    @Test func theTypedRemoteAddressIsSharedAndTriedAfterTheLocalOne() throws {
        let pad = device(), phone = device()
        var mac = Computer(name: "Studio", host: "studio.local")
        mac.remoteHost = "studio.example.com"
        try pad.save(mac)
        phone.sync()
        let there = try #require(phone.computers.first)
        #expect(there.remoteHost == "studio.example.com")
        #expect(MacRoute.addresses(of: there) == ["studio.local", "studio.example.com"])
        #expect(MacRoute.meshAddresses(of: there) == ["studio.example.com"])
        #expect(MacRoute.shown(of: there) == ("studio.local", "studio.example.com"))
    }

    @Test func nothingLeavesUntilItIsTurnedOn() throws {
        let pad = device()
        pad.syncs = { false }
        try pad.save(Computer(name: "Studio", host: "studio.local"))
        pad.sync()
        #expect(cloud.dictionaryRepresentation.isEmpty)
        pad.syncs = { true }
        pad.sync()
        #expect(cloud.dictionaryRepresentation.count == 1)
    }
}
