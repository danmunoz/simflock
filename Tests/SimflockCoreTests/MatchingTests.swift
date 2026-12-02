import Foundation
import SimflockCore
import SimflockTestSupport
import Testing

/// Matching order, names, claim IDs, the key, the lease, and the claim's output.
@Suite struct MatchingTests {
    typealias P = Pool
    static let checkout = "/Users/tester/Repos/app"
    static let kind = SimulatorKind(set: "base", deviceType: Pool.deviceType, runtime: Pool.runtime)

    func order(
        _ records: [SimulatorRecord], _ listed: [ListedSimulator], claims: [ClaimRecord] = [], project: String? = nil,
        app: String? = nil
    ) -> [String] {
        let state = State(simulators: records, claims: claims)
        return Matching.candidates(
            in: state, listed: Reconcile.index(P.listings(listed).devices), kind: Self.kind, checkout: Self.checkout,
            project: project, app: app
        ).map { state.simulators[$0].name }
    }

    func record(
        _ number: Int, mine: Bool = false, used: Double? = nil, slimmed: Bool = true, project: String? = nil, apps: [String]? = nil
    ) -> SimulatorRecord {
        var record = P.record(number)
        record.lastCheckout = mine ? Self.checkout : "/Users/tester/Repos/other"
        record.lastUsed = used.map { P.now.addingTimeInterval($0) }
        record.slimmed = slimmed
        record.lastProject = project
        record.apps = apps
        return record
    }

    @Test func warmMineThenWarmThenShutDownMineThenMostRecentlyUsed() {
        let records = [
            record(1, used: -10), record(2, mine: true, used: -100), record(3, used: -5),
            record(4, mine: true, used: -1000), record(5, used: -20), record(6, used: -1),
        ]
        let listed = [
            P.listed(1, .shutdown), P.listed(2, .shutdown), P.listed(3, .booted), P.listed(4, .booted),
            P.listed(5, .shutdown), P.listed(6, .booting),
        ]
        #expect(order(records, listed) == [
            "simflock base 4",  // 1. warm, this checkout
            "simflock base 6", "simflock base 3",  // 2. warm, most recently used first
            "simflock base 2",  // 3. shut down, this checkout
            "simflock base 1", "simflock base 5",  // 4. shut down, most recently used first
        ])
    }

    /// The app first, even a shut-down simulator before a warm one; then warm before shut down.
    /// Within each: this checkout, then this project, then slimmed, then the most recently used.
    @Test func appThenWarmThenCheckoutThenProjectThenSlimmed() {
        let app = "com.example.app.brand-a"
        let records = [
            record(1, used: -1),  // warm, nothing in common
            record(2, used: -50, project: "app"),  // warm, this project
            record(3, mine: true, used: -100),  // warm, this checkout
            record(4, used: -500, apps: ["com.example.other", app]),  // warm, has the app
            record(5, used: -1, apps: [app]),  // shut down, has the app
            record(6, mine: true, used: -1),  // shut down, this checkout
        ]
        let listed = [
            P.listed(1, .booted), P.listed(2, .booted), P.listed(3, .booted), P.listed(4, .booted),
            P.listed(5, .shutdown), P.listed(6, .shutdown),
        ]
        #expect(order(records, listed, project: "app", app: app) == [
            "simflock base 4", "simflock base 5",  // has the app: warm, then shut down
            "simflock base 3", "simflock base 2", "simflock base 1",  // no app, warm: checkout, project, recent
            "simflock base 6",  // no app, shut down
        ])
        #expect(order(records, listed) == [
            "simflock base 3", "simflock base 1", "simflock base 2", "simflock base 4",
            "simflock base 6", "simflock base 5",
        ])
        let unslimmedProject = [record(1, used: -1, project: "app", apps: [app]), record(2, used: -100, project: "app"),
                                record(3, used: -1, slimmed: false, project: "app"), record(4, used: -1)]
        #expect(order(unslimmedProject, (1...4).map { P.listed($0, .shutdown) }, project: "app", app: app) == [
            "simflock base 1", "simflock base 2", "simflock base 3", "simflock base 4",
        ])
    }

    @Test func aShutDownSimulatorWithTheAppComesBeforeAWarmOneWithoutIt() {
        let app = "com.example.app"
        let records = [record(1, used: -1), record(2, used: -100, apps: [app])]
        let listed = [P.listed(1, .booted), P.listed(2, .shutdown)]
        #expect(order(records, listed, app: app) == ["simflock base 2", "simflock base 1"])
        #expect(order(records, listed) == ["simflock base 1", "simflock base 2"])
        #expect(order(records, listed, app: "com.example.missing") == ["simflock base 1", "simflock base 2"])
    }

    @Test func appMustBeABundleID() throws {
        for good in ["com.example.app", "com.jaja.app.uk-ASDA", "a.b", "com.example.my_app"] {
            try ClaimArguments.checkApp(good)
        }
        try ClaimArguments.checkApp(nil)
        for bad in ["", "app", "/Applications/App.app", "Build/App.app/", "731AA6AB-6AAF-4A00-B18F-7BEC91442D3F", "com..app",
                    "com.example.app.", "My App.ios"] {
            #expect(throws: SimflockError.self, "accepted: \(bad)") { try ClaimArguments.checkApp(bad) }
        }
    }

    @Test func recordedAppsAreSortedUniqueAndAbsentWhenEmpty() {
        var record = P.record(1)
        record.record(apps: ["b.app", "a.app", "b.app"])
        #expect(record.apps == ["a.app", "b.app"])
        #expect(record.has(app: "a.app"))
        record.record(apps: [])
        #expect(record.apps == nil)
        #expect(!record.has(app: "a.app"))
    }

    @Test func aSlimmedSimulatorComesBeforeOneThatNeedsAPrepareWithinAStep() {
        let records = [record(1, used: -1, slimmed: false), record(2, used: -100)]
        #expect(order(records, [P.listed(1, .shutdown), P.listed(2, .shutdown)]) == ["simflock base 2", "simflock base 1"])
    }

    @Test func onlyFreeSimulatorsOfExactlyThatKind() {
        var busy = record(1)
        busy.busy = P.busy(.reset, owner: P.agent)
        var otherSet = record(3)
        otherSet.set = "widgets"
        var otherDevice = record(4)
        otherDevice.deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
        var otherRuntime = record(5)
        otherRuntime.runtime = "com.apple.CoreSimulator.SimRuntime.iOS-26-0"
        var dedicated = record(6)
        dedicated.dedicatedProject = "app"
        let nameOnly = P.record(7, udid: .some(nil))
        let unlisted = record(8)
        let shuttingDown = record(9)
        let free = record(10)
        let records = [busy, record(2), otherSet, otherDevice, otherRuntime, dedicated, nameOnly, unlisted, shuttingDown, free]
        let listed = [1, 2, 3, 4, 5, 6, 10].map { P.listed($0, .booted) } + [P.listed(9, .shuttingDown)]
        #expect(order(records, listed, claims: [P.claim(2)]) == ["simflock base 10"])
    }

    @Test func newNameIsTheLowestNumberNoRecordAndNoListedSimulatorUses() {
        let state = State(simulators: [P.record(1), P.record(3), P.record(2, set: "widgets")])
        let listed = [P.listed(2, .shutdown, name: "simflock base 2"), P.listed(9, .shutdown, name: "simflock base 4")]
        #expect(Matching.newName(set: "base", state: state, listed: listed) == "simflock base 5")
        #expect(Matching.newName(set: "base", state: State(), listed: []) == "simflock base 1")
        #expect(Matching.newName(set: "base", state: State(simulators: [P.record(2)]), listed: []) == "simflock base 1")
        #expect(Matching.newName(set: "widgets", state: state, listed: listed) == "simflock widgets 1")
    }

    @Test func claimIDIsCDashEightHexDigitsUniqueAmongLiveClaims() {
        var values: [UInt32] = [0x7f2a, 0x7f2a, 0x00b1]
        let id = Matching.claimID(taken: ["c-00007f2a"]) { values.removeFirst() }
        #expect(id == "c-000000b1")
        #expect(id.range(of: #"^c-[0-9a-f]{8}$"#, options: .regularExpression) != nil)
        // A generator that only collides still ends: it counts up from its last value to the first free one.
        #expect(Matching.claimID(taken: ["c-00000000", "c-00000001"]) { 0 } == "c-00000002")
    }

    @Test func leaseIsTwoHoursInWholeMilliseconds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000.1234)
        let end = ClaimTiming.leaseEnd(from: now)
        #expect(Milliseconds.of(end) == Milliseconds.of(now) + 7_200_000)
        #expect(Milliseconds.canonical(end) == end)
        #expect(ClaimTiming.leaseMinutes == 120)
    }

    @Test func keyHoldsWhatTheCallerGaveAndTheIdentity() throws {
        let catalog = try Fixture.catalog()
        let checkout = Checkout(root: Self.checkout, project: "app", mainWorktree: nil, gitCommonDir: nil, isWorkingTree: false)
        let resolver = RequestResolver(catalog: catalog, config: Config())
        let plain = try resolver.resolve(RequestArguments(), checkout: checkout, manifest: nil)
        let given = try resolver.resolve(RequestArguments(device: "iPhone 18 Pro", runtime: "27.2"), checkout: checkout, manifest: nil)

        let hook = AgentIdentity(kind: .claudeCode, session: "s1", agent: "a1")
        let request = ClaimRequest(resolved: plain, name: nil, identity: hook, commandLine: "simflock claim", catalog: catalog)
        #expect(request.key == ClaimKey(checkout: Self.checkout, set: "base", identity: "s1/a1"))
        #expect(request.kind == Self.kind)
        #expect(request.project == "app")
        // --app is a preference, not part of the key.
        let withApp = ClaimRequest(
            resolved: plain, name: nil, identity: hook, commandLine: "simflock claim --app a.b", app: "a.b", catalog: catalog
        )
        #expect(withApp.key == request.key)
        #expect(withApp.app == "a.b")

        let flagged = ClaimRequest(resolved: given, name: "ui", identity: AgentIdentity(kind: .other), commandLine: "", catalog: catalog)
        #expect(flagged.key == ClaimKey(
            checkout: Self.checkout, set: "base", deviceType: P.deviceType, runtime: P.runtime, name: "ui", identity: nil
        ))
        #expect(ClaimRequest.releaseCommand(claimID: "c-7f2a5c13") == "simflock release --claim c-7f2a5c13")

        #expect(AgentIdentity(kind: .claudeCode, session: "s1").claimIdentity == "s1")
        #expect(AgentIdentity(kind: .codex, session: "s1", agent: "t1").claimIdentity == "s1/t1")
        #expect(AgentIdentity(kind: .other).claimIdentity == nil)
    }
}
