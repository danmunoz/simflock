import Foundation
@testable import SimflockCore
import SimflockTestSupport
import Testing

/// The catalog and the profile files.
@Suite struct ServiceSetsTests {
    /// The four profiles, byte for byte. Every category and daemon is one SimSlim 0.15.0 lists
    /// (`simslim profiles`), checked 2026-11-24.
    @Test(arguments: [
        (ServiceSet.base, #"{"name":"base","description":"simflock base: StoreKit, PhotosPicker, universal links and map snapshots stay on","except":["store","photos"],"keep":["com.apple.swcd","com.apple.MapKit.SnapshotService"]}"#),
        (.account, #"{"name":"account","description":"simflock account: base plus iCloud and Apple Account","except":["store","photos","icloud"],"keep":["com.apple.swcd","com.apple.MapKit.SnapshotService"]}"#),
        (.intelligence, #"{"name":"intelligence","description":"simflock intelligence: base plus Siri, Spotlight, App Intents and model assets","except":["store","photos","siri","search"],"keep":["com.apple.swcd","com.apple.MapKit.SnapshotService","com.apple.linkd","com.apple.mobileassetd"]}"#),
        (.widgets, #"{"name":"widgets","description":"simflock widgets: base plus widgets and wallpaper","except":["store","photos","widgets"],"keep":["com.apple.swcd","com.apple.MapKit.SnapshotService"]}"#),
    ])
    func profileJSON(set: ServiceSet, json: String) {
        #expect(set.profile.json.compact == json)
        #expect(set.profile.fileContents == Array((json + "\n").utf8))
    }

    @Test func everySetIsBasePlusItsOwnServices() {
        let base = ServiceSet.base.profile
        for set in ServiceSet.allCases {
            #expect(Array(set.profile.except.prefix(2)) == base.except)
            #expect(Array(set.profile.keep.prefix(2)) == base.keep)
            #expect(set.profile.name == set.rawValue)
        }
    }

    @Test func catalogCostsDedicationAndWhenLines() {
        #expect(ServiceSet.names == ["base", "account", "intelligence", "widgets"])
        #expect(ServiceSet.allCases.map(\.costGB) == [3.8, 4.0, 5.3, 8.5])
        #expect(ServiceSet.allCases.filter(\.isDedicated) == [.account])
        #expect(ServiceSet.default == .base)
        #expect(ServiceSet.base.when.hasSuffix("The default"))
        #expect(ServiceSet.account.when.hasSuffix("Dedicated per project"))
        #expect(ServiceSet.allCases.allSatisfy { !$0.when.isEmpty })
    }

    @Test func unknownSetNameIsUsageCarryingSets() {
        #expect(throws: SimflockError(
            .usage, message: "Unknown service set \"app\". The sets are base, account, intelligence, widgets.",
            extras: [("sets", ["base", "account", "intelligence", "widgets"])]
        )) {
            try ServiceSet.named("app")
        }
        #expect(throws: Never.self) { try ServiceSet.named("widgets") }
    }
}

/// `profiles/<set>.json` in the state folder, against real files.
@Suite struct ProfileStoreTests {
    let scratch = ScratchFolder()

    var store: ProfileStore {
        ProfileStore(paths: Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_HOME": scratch.path("home")])))
    }

    func inode(_ url: URL) throws -> UInt64 {
        try #require(FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.systemFileNumber] as? UInt64)
    }

    @Test func writtenOnDemand() throws {
        let url = try store.ensure(.intelligence)
        #expect(url.path(percentEncoded: false) == scratch.path("home/profiles/intelligence.json"))
        #expect(try Array(Data(contentsOf: url)) == ServiceSet.intelligence.profile.fileContents)
        let others = try FileManager.default.contentsOfDirectory(atPath: scratch.path("home/profiles"))
        #expect(others == ["intelligence.json"])
    }

    @Test func rewrittenWhenTheBuiltInProfileChanged() throws {
        let url = store.url(for: .base)
        scratch.write("home/profiles/base.json", #"{"name":"base","except":["store"],"keep":[]}"#)
        try store.ensure(.base)
        #expect(try Array(Data(contentsOf: url)) == ServiceSet.base.profile.fileContents)
    }

    @Test func leftAloneWhenEqual() throws {
        let url = try store.ensure(.widgets)
        let before = try inode(url)
        try store.ensure(.widgets)
        #expect(try inode(url) == before)
    }

    @Test func twoWritersAtOnceLeaveOneWholeFile() throws {
        let store = store
        scratch.write("home/profiles/account.json", "stale")
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            _ = try? store.ensure(.account)
        }
        #expect(try Array(Data(contentsOf: store.url(for: .account))) == ServiceSet.account.profile.fileContents)
        let left = try FileManager.default.contentsOfDirectory(atPath: scratch.path("home/profiles"))
        #expect(left == ["account.json"])
    }

    @Test func unwritableStateFolderIsSandboxed() throws {
        scratch.folder("locked")
        chmod(scratch.path("locked"), 0o500)
        defer { chmod(scratch.path("locked"), 0o700) }
        let store = ProfileStore(paths: Paths(environment: FakeEnvironment(variables: ["SIMFLOCK_HOME": scratch.path("locked")])))
        #expect(throws: Thrown(.sandboxed)) { try catchID { try store.ensure(.base) } }
    }
}
