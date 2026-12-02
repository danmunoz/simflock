/// The catalog of service sets. The names are the same in every project.
public enum ServiceSet: String, Sendable, CaseIterable, Codable {
    case base
    case account
    case intelligence
    case widgets

    /// The set `claim` and `release` use when neither the command nor the manifest names one.
    public static let `default`: ServiceSet = .base

    /// Every set name, in catalog order; the `sets` field of `usage`.
    public static var names: [String] { allCases.map(\.rawValue) }

    /// Memory cost in GB, measured on iOS 27.2 with an app running for 5 minutes
    /// (`Scripts/measure-costs.sh`). `account` is estimated as `base` plus 0.2 GB.
    public var costGB: Double {
        switch self {
        case .base: 3.8
        case .account: 4.0
        case .intelligence: 5.3
        case .widgets: 8.5
        }
    }

    /// A dedicated set gets one simulator per project, never shared, never evicted.
    public var isDedicated: Bool { self == .account }

    /// Its line in the skill's catalog (`SkillText`).
    public var when: String {
        switch self {
        case .base:
            "UI flows, UI tests, bug repro; StoreKit, PhotosPicker, universal links, MKMapSnapshotter. The default"
        case .account:
            "Sign in with Apple, CloudKit, Apple Account flows. Dedicated per project"
        case .intelligence:
            "Spotlight, App Intents and Shortcuts, Siri, Recents in Files and the document picker, on-device models "
                + "(Foundation Models; the Mac needs Apple Intelligence turned on). On any other set the model reports "
                + "`modelNotReady`. A model request in the first minute after a boot can fail: retry it"
        case .widgets:
            "Home or Lock Screen widgets, Live Activities, anything showing the wallpaper"
        }
    }

    /// The SimSlim profile: categories left enabled (`except`) and single daemons kept (`keep`).
    /// Every name is one SimSlim 0.15.0 accepts (`simslim profiles <category>`).
    public var profile: SimSlimProfile {
        let baseExcept = ["store", "photos"]
        let baseKeep = ["com.apple.swcd", "com.apple.MapKit.SnapshotService"]
        switch self {
        case .base:
            return SimSlimProfile(
                name: "base",
                description: "simflock base: StoreKit, PhotosPicker, universal links and map snapshots stay on",
                except: baseExcept, keep: baseKeep
            )
        case .account:
            return SimSlimProfile(
                name: "account", description: "simflock account: base plus iCloud and Apple Account",
                except: baseExcept + ["icloud"], keep: baseKeep
            )
        case .intelligence:
            return SimSlimProfile(
                name: "intelligence",
                description: "simflock intelligence: base plus Siri, Spotlight, App Intents and model assets",
                except: baseExcept + ["siri", "search"], keep: baseKeep + ["com.apple.linkd", "com.apple.mobileassetd"]
            )
        case .widgets:
            return SimSlimProfile(
                name: "widgets", description: "simflock widgets: base plus widgets and wallpaper",
                except: baseExcept + ["widgets"], keep: baseKeep
            )
        }
    }

    /// The set a name means, or `usage` carrying `sets`.
    public static func named(_ name: String) throws(SimflockError) -> ServiceSet {
        guard let set = ServiceSet(rawValue: name) else {
            throw SimflockError(
                .usage,
                message: "Unknown service set \"\(name)\". The sets are \(names.joined(separator: ", ")).",
                extras: [("sets", .array(names.map { .string($0) }))]
            )
        }
        return set
    }
}

/// A SimSlim `--profile` file. SimSlim accepts only these four keys.
public struct SimSlimProfile: Sendable, Equatable {
    public var name: String
    public var description: String
    public var except: [String]
    public var keep: [String]

    public init(name: String, description: String, except: [String], keep: [String]) {
        self.name = name
        self.description = description
        self.except = except
        self.keep = keep
    }

    public var json: JSONValue {
        .object([
            ("name", .string(name)),
            ("description", .string(description)),
            ("except", .array(except.map { .string($0) })),
            ("keep", .array(keep.map { .string($0) })),
        ])
    }

    /// The bytes of `profiles/<set>.json`: compact JSON and a newline.
    public var fileContents: [UInt8] { Array((json.compact + "\n").utf8) }
}
