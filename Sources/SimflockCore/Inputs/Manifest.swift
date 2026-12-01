import Foundation

/// `.simflock.json` at the root of a checkout. Every key is optional. Anything else, a value of the wrong kind, an empty string or an unknown set in
/// `default` is `manifest_invalid`, naming the file and the key.
public struct Manifest: Sendable, Equatable {
    public static let fileName = ".simflock.json"
    public static let keys = ["name", "device", "runtime", "default"]

    /// Overrides the project identity.
    public var name: String?
    /// A device type's display name or identifier, as written.
    public var device: String?
    /// A version such as `18.5` or a runtime identifier, as written.
    public var runtime: String?
    /// The set used when the command names none.
    public var defaultSet: ServiceSet?
    /// The file it was read from.
    public var file: URL

    public init(name: String? = nil, device: String? = nil, runtime: String? = nil, defaultSet: ServiceSet? = nil, file: URL) {
        self.name = name
        self.device = device
        self.runtime = runtime
        self.defaultSet = defaultSet
        self.file = file
    }

    /// The manifest that applies to a checkout: its own, else its main worktree's, else none.
    public static func find(for checkout: Checkout) throws(SimflockError) -> Manifest? {
        var folders = [checkout.root]
        if let main = checkout.mainWorktree, main != checkout.root { folders.append(main) }
        for folder in folders {
            let file = URL(filePath: folder, directoryHint: .isDirectory).appending(path: fileName, directoryHint: .notDirectory)
            if let manifest = try load(from: file) { return manifest }
        }
        return nil
    }

    /// The manifest in `file`, or nil when there is no such file.
    public static func load(from file: URL) throws(SimflockError) -> Manifest? {
        let path = file.path(percentEncoded: false)
        let pairs: [(String, JSONValue)]
        do {
            pairs = try JSONFile.object(at: file)
        } catch {
            switch error {
            case .missing:
                return nil
            case let .unreadable(reason):
                throw invalid("simflock cannot read the manifest \(path): \(reason).")
            case .notJSON:
                throw invalid("The manifest \(path) is not valid JSON.")
            case .notAnObject:
                throw invalid("The manifest \(path) must hold one JSON object with the keys \(keyList).")
            }
        }
        var manifest = Manifest(file: file)
        for (key, value) in pairs {
            guard keys.contains(key) else {
                throw invalid("The manifest \(path) has an unknown key \"\(key)\". The keys are \(keyList).")
            }
            guard case let .string(text) = value, !text.isEmpty else {
                throw invalid("The manifest \(path) has \"\(key)\": \(JSONFile.describe(value)); it must be a string that is not empty.")
            }
            switch key {
            case "name": manifest.name = text
            case "device": manifest.device = text
            case "runtime": manifest.runtime = text
            default:
                guard let set = ServiceSet(rawValue: text) else {
                    throw SimflockError(
                        .manifestInvalid,
                        message: "The manifest \(path) has \"default\": \"\(text)\", which is not a service set. "
                            + "The sets are \(ServiceSet.names.joined(separator: ", ")).",
                        extras: [("sets", .array(ServiceSet.names.map { .string($0) }))]
                    )
                }
                manifest.defaultSet = set
            }
        }
        return manifest
    }

    private static var keyList: String { keys.map { "\"\($0)\"" }.joined(separator: ", ") }

    static func invalid(_ message: String) -> SimflockError {
        SimflockError(.manifestInvalid, message: message)
    }
}
