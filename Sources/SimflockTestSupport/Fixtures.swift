import Foundation
import SimflockCore

/// Recorded tool output under `Tests/Fixtures/`, scrubbed: stock device names and `simflock …`
/// only, made-up UDIDs, `/Users/tester` for the home folder.
public enum Fixture {
    public static let folder = URL(filePath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Tests/Fixtures", directoryHint: .isDirectory)

    public static func url(_ path: String) -> URL {
        folder.appending(path: path, directoryHint: .notDirectory)
    }

    public static func data(_ path: String) -> Data {
        guard let data = try? Data(contentsOf: url(path)) else { fatalError("missing fixture \(path)") }
        return data
    }

    public static func text(_ path: String) -> String {
        String(decoding: data(path), as: UTF8.self)
    }

    /// The catalog recorded on Xcode 27.2: iOS 27.2 and the Duo-only iOS 27.2 runtime.
    public static func catalog() throws -> DeviceCatalog {
        try DeviceCatalog.parse(deviceTypes: data("simctl/devicetypes.json"), runtimes: data("simctl/runtimes.json"))
    }
}

/// A `SimflockError` reduced to its identifier, so `#expect(throws:)` can compare identifiers.
public struct Thrown: Error, Equatable {
    public let id: ErrorID
    public init(_ id: ErrorID) { self.id = id }
}

/// Runs `body` and rethrows a `SimflockError` as `Thrown`.
public func catchID<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as SimflockError {
        throw Thrown(error.id)
    }
}
