import SimflockCore
import Testing

struct VersionTests {
    @Test func noStampPrintsTheVersionAlone() {
        #expect(SimflockVersion.display(stamp: nil) == SimflockVersion.current)
        #expect(SimflockVersion.display(stamp: "") == SimflockVersion.current)
        #expect(SimflockVersion.display(stamp: "  \n") == SimflockVersion.current)
    }

    @Test func aStampFollowsTheVersion() {
        #expect(
            SimflockVersion.display(stamp: "build 88, 66d095e, 2026-11-27 14:45 UTC\n")
                == "\(SimflockVersion.current) (build 88, 66d095e, 2026-11-27 14:45 UTC)"
        )
    }

    @Test func onlyTheFirstLineOfAStampCounts() {
        #expect(SimflockVersion.display(stamp: " build 3, abc1234-dirty \nextra") == "\(SimflockVersion.current) (build 3, abc1234-dirty)")
    }
}
