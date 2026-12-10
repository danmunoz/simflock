import Foundation

/// Claims whose flags named another device type or runtime than the project's manifest
/// (`manifestDiffers` in the `claim` and `resume` events), grouped, for `doctor`. A manifest
/// often copies values the project names elsewhere; when agents keep passing others, the
/// manifest is stale and `simflock init` updates it.
public struct ManifestDrift: Sendable, Equatable {
    /// One key's two values, as identifiers (or the manifest's text when it no longer resolved).
    public struct Difference: Sendable, Equatable {
        public var manifest: String
        public var flag: String

        public init(manifest: String, flag: String) {
            self.manifest = manifest
            self.flag = flag
        }
    }

    public var device: Difference?
    public var runtime: Difference?
    /// How many events carry exactly these values.
    public var count: Int
    /// The time of the latest one, as the log has it.
    public var last: String

    public init(device: Difference?, runtime: Difference?, count: Int, last: String) {
        self.device = device
        self.runtime = runtime
        self.count = count
        self.last = last
    }

    /// The groups for the events that name `manifestFile`, the most recent first. Events before
    /// `since` (the manifest's last change) are left out: they were about an older manifest.
    /// Unparseable lines are skipped.
    public static func evaluate(lines: [String], manifestFile: String, since: Date?) -> [ManifestDrift] {
        var groups: [ManifestDrift] = []
        for line in lines where line.contains("\"manifestDiffers\"") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let kind = object["event"] as? String, kind == "claim" || kind == "resume",
                  let text = object["time"] as? String, let time = Milliseconds.parse(text),
                  let differs = object["manifestDiffers"] as? [String: Any],
                  differs["file"] as? String == manifestFile
            else { continue }
            if let since, time < since { continue }
            let device = difference(differs["device"])
            let runtime = difference(differs["runtime"])
            guard device != nil || runtime != nil else { continue }
            if let index = groups.firstIndex(where: { $0.device == device && $0.runtime == runtime }) {
                groups[index].count += 1
                if text > groups[index].last { groups[index].last = text }
            } else {
                groups.append(ManifestDrift(device: device, runtime: runtime, count: 1, last: text))
            }
        }
        return groups.sorted { $0.last > $1.last }
    }

    private static func difference(_ value: Any?) -> Difference? {
        guard let pair = value as? [String: Any], let manifest = pair["manifest"] as? String, let flag = pair["flag"] as? String
        else { return nil }
        return Difference(manifest: manifest, flag: flag)
    }

    /// Reads `events.1.jsonl` and `events.jsonl` without the state lock (they are append-only),
    /// for the manifest that applies here.
    public static func read(paths: Paths, manifest: Manifest) -> [ManifestDrift] {
        var lines: [String] = []
        for name in [EventLog.rotatedFileName, EventLog.fileName] {
            let file = paths.stateFolder.appending(path: name, directoryHint: .notDirectory)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            lines += text.split(separator: "\n").map(String.init)
        }
        let path = manifest.file.path(percentEncoded: false)
        let changed = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        return evaluate(lines: lines, manifestFile: path, since: changed)
    }

    /// `simflock init …` with the values the flags named, as names where `catalog` has them.
    public func fix(catalog: DeviceCatalog?) -> String {
        var words = ["simflock", "init"]
        if let device {
            words += ["--device", CommandSkeleton.shellQuoted(catalog?.deviceType(identifier: device.flag)?.name ?? device.flag)]
        }
        if let runtime {
            words += ["--runtime", CommandSkeleton.shellQuoted(catalog?.runtime(identifier: runtime.flag)?.version ?? runtime.flag)]
        }
        return words.joined(separator: " ")
    }

    public func json(catalog: DeviceCatalog?) -> JSONValue {
        func pair(_ difference: Difference) -> JSONValue {
            .object([("manifest", .string(difference.manifest)), ("flag", .string(difference.flag))])
        }
        var pairs: [(String, JSONValue)] = [("count", .int(count)), ("last", .string(last))]
        if let device { pairs.append(("device", pair(device))) }
        if let runtime { pairs.append(("runtime", pair(runtime))) }
        pairs.append(("fix", .string(fix(catalog: catalog))))
        return .object(pairs)
    }
}
