import SimflockCore
import Testing

@Suite struct ReportLayoutTests {
    @Test func theHomeFolderBecomesATildeOnlyWhereAPathStarts() {
        let home = "/Users/dan"
        #expect(ReportLayout.abbreviateAll("/Users/dan/a is at (/Users/dan/b), \"/Users/dan/c\" and x=/Users/dan/d", home: home)
            == "~/a is at (~/b), \"~/c\" and x=~/d")
        #expect(ReportLayout.abbreviateAll("/Volumes/X/Users/dan/a and /private/Users/dan/b and /Users/dan2/c", home: home)
            == "/Volumes/X/Users/dan/a and /private/Users/dan/b and /Users/dan2/c")
        #expect(ReportLayout.abbreviateAll("/Users/dan/a", home: "/") == "/Users/dan/a")
        #expect(ReportLayout.abbreviateAll("/Users/dan/a", home: "/Users/dan/") == "~/a")
    }

    @Test func aLabelledValueThatFitsStaysAsItIsAndALongOneBreaksBeforeADot() {
        #expect(ReportLayout.labelled("Disk", "75.7 GB free · the pool takes 0.0 GB", labelWidth: 6, gap: 3, width: 78)
            == [" Disk     75.7 GB free · the pool takes 0.0 GB"])
        #expect(ReportLayout.labelled("Memory", "aaaa bbbb · cccc dddd · eeee", labelWidth: 6, gap: 3, width: 30)
            == [" Memory   aaaa bbbb", "          cccc dddd · eeee"])
    }

    @Test func aBulletHangsItsContinuationUnderTheText() {
        #expect(ReportLayout.bullet("!", "one two three four", width: 16) == ["   ! one two", "     three four"])
    }
}
