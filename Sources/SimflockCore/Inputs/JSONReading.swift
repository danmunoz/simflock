import Foundation

extension JSONValue: Decodable {
    /// Reads any JSON value. Object keys come out sorted, so messages about them are stable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            let object = try container.decode([String: JSONValue].self)
            self = .object(object.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
        }
    }
}

/// Reads the small JSON files simflock reads: `.simflock.json` and `config.json`.
enum JSONFile {
    enum Failure: Error {
        case missing
        case unreadable(String)
        case notJSON
        case notAnObject
    }

    /// The file's top-level object, keys sorted.
    static func object(at url: URL) throws(Failure) -> [(String, JSONValue)] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            throw .missing
        } catch {
            let reason = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription
                ?? error.localizedDescription
            throw .unreadable(reason)
        }
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw .notJSON
        }
        guard case let .object(pairs) = value else { throw .notAnObject }
        return pairs
    }

    /// How a value reads in a message: its JSON text.
    static func describe(_ value: JSONValue) -> String {
        value.compact
    }
}
