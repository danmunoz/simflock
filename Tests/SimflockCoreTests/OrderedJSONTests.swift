import Foundation
import SimflockCore
import Testing

/// The settings reader keeps every key in order and prints as `JSON.stringify(_, null, indent)`.
@Suite struct OrderedJSONTests {
    @Test func keepsKeyOrderAndRoundTripsPrettyText() throws {
        let text = """
            {
              "zeta": 1,
              "alpha": {
                "b": [true, false, null],
                "a": "x"
              },
              "empty": {},
              "list": [],
              "pi": 3.5,
              "big": -12
            }

            """
        let value = try OrderedJSON.parse(text)
        guard case let .object(pairs) = value else { Issue.record("not an object"); return }
        #expect(pairs.map(\.0) == ["zeta", "alpha", "empty", "list", "pi", "big"])
        #expect(value["alpha"]?["b"] == [true, false, nil])
        let expected = """
            {
              "zeta": 1,
              "alpha": {
                "b": [
                  true,
                  false,
                  null
                ],
                "a": "x"
              },
              "empty": {},
              "list": [],
              "pi": 3.5,
              "big": -12
            }

            """
        #expect(OrderedJSON.pretty(value, indent: OrderedJSON.indent(of: text)) == expected)
    }

    @Test func detectsTheFilesIndent() {
        #expect(OrderedJSON.indent(of: "{\n    \"a\": 1\n}") == "    ")
        #expect(OrderedJSON.indent(of: "{\n\t\"a\": 1\n}") == "\t")
        #expect(OrderedJSON.indent(of: "{\"a\":1}") == "  ")
    }

    @Test func readsEscapesAndSurrogatePairs() throws {
        let value = try OrderedJSON.parse(#"{"s": "a\"b\\c\/d\né😀"}"#)
        #expect(value["s"]?.stringValue == "a\"b\\c/d\né😀")
    }

    @Test func aDuplicateKeyKeepsItsPlaceAndTheLastValue() throws {
        let value = try OrderedJSON.parse(#"{"a": 1, "b": 2, "a": 3}"#)
        #expect(value == .object([("a", 3), ("b", 2)]))
    }

    @Test(arguments: ["", "{", #"{"a" 1}"#, "[1,]", #"{"a": 1} x"#, "tru", #""\x""#, "{\"a\": \"\u{01}\"}", "01x"])
    func rejectsWhatIsNotJSON(_ text: String) {
        #expect(throws: OrderedJSON.ParseError.self) { try OrderedJSON.parse(text) }
    }

    @Test func settingReplacesInPlaceOrAppends() {
        let value: JSONValue = .object([("a", 1), ("b", 2)])
        #expect(value.setting("a", to: 9) == .object([("a", 9), ("b", 2)]))
        #expect(value.setting("c", to: 3) == .object([("a", 1), ("b", 2), ("c", 3)]))
    }
}
