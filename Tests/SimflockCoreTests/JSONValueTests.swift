import Foundation
import SimflockCore
import Testing

@Suite struct JSONValueTests {
    @Test func compactKeepsKeyOrderWithoutSpaces() {
        let value: JSONValue = .object([("z", 1), ("a", true), ("m", nil), ("list", ["x", true]), ("d", .double(15.4))])
        #expect(value.compact == #"{"z":1,"a":true,"m":null,"list":["x",true],"d":15.4}"#)
    }

    @Test func stringsAreEscapedOntoOneLine() throws {
        let raw = "quote \" backslash \\ newline \n tab \t bell \u{07} line-sep \u{2028} é 🙂"
        let line = Output.successLine(.object([("s", .string(raw))]))
        #expect(line.filter { $0 == "\n" }.count == 1)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
        #expect(object["s"] == raw)
    }

    @Test func nonFiniteNumbersBecomeNull() {
        #expect(JSONValue.double(.nan).compact == "null")
        #expect(JSONValue.double(.infinity).compact == "null")
    }

    @Test func successLineIsOneObjectAndANewline() {
        #expect(Output.successLine(.object([("udid", "ABC")])) == "{\"udid\":\"ABC\"}\n")
    }
}
